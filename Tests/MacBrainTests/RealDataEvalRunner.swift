import Foundation
@testable import MacBrain

/// A reason the eval cannot run on this machine; the test reports it as a skip.
struct RealDataEvalSkip: Error, CustomStringConvertible {
    let description: String
}

struct RealDataEvalConfiguration: Sendable {
    /// Holds `macbrain.sqlite` (+ `-wal`, `-shm`) and `local-sources.json`.
    /// Only ever read: the runner works on a temporary copy.
    let dataDirectory: URL
    let questionsFile: URL
    let resultsDirectory: URL
    let chatModel: String
    let embeddingModel: String
    /// Short git revision used in the results file name.
    let revision: String
    var questionTimeout: Duration = .seconds(180)
    /// How long a timed-out question waits for its cancelled responder to
    /// hand over the trace before it is scored without one.
    var traceGracePeriod: Duration = .seconds(2)
    /// Where the temporary copy of the data directory is created.
    var workRoot: URL = FileManager.default.temporaryDirectory
    /// Steps run on the copy before the questions (`MACBRAIN_EVAL_PREPARE`).
    var preparation: EvalPreparationOptions = .none
    /// Where prepared copies are kept when `preparation.usesCache` is set
    /// (`eval/snapshots`); `nil` disables the cache.
    var preparedCacheRoot: URL?
    /// Receives the counts-only preparation progress lines.
    var log: @Sendable (String) -> Void = EvalProgressLog.write
    /// The app's own data directory. A prepared cache of it would be one more
    /// full copy of the live index per run (its files change constantly), so
    /// the cache is off when `dataDirectory` is this directory.
    var liveDataDirectory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacBrain", isDirectory: true)
    /// Prepared copies of one snapshot name kept when a new one is stored.
    var preparedCacheEntriesKept = 2
    /// The intent check in front of the rule gate, as the app installs it;
    /// `nil` runs the rule gate alone.
    var intentClassifier: (any QuestionIntentClassifying)?
    /// The instant the pipeline treats as now (`MACBRAIN_EVAL_NOW`), so that
    /// "last Tuesday" means the same day on every run over one snapshot;
    /// `nil` leaves the system clock.
    var now: Date?
    /// Which items are about each question, by question ID
    /// (`eval/relevance.local.json`); `nil` scores no relevance beyond the
    /// labels in the questions file.
    var relevanceFile: URL?
}

/// The index a run asks its questions of: a migrated, prepared private copy.
struct EvalPreparedIndex: Sendable {
    let database: MacBrainDatabase
    let repository: LocalSourceRepository
    let databaseURL: URL
    let preparation: EvalPreparationReport
}

struct RealDataEvalResult: Sendable {
    let report: EvalRunReport
    let markdownURL: URL
    let jsonURL: URL
}

/// Runs the production answer pipeline (without the response cache) over a
/// copy of a MacBrain data directory and scores it against the questions
/// file. Never prints or writes answer text, titles, or evidence.
struct RealDataEvalRunner {
    static let databaseFileName = "macbrain.sqlite"
    static let sourcesFileName = "local-sources.json"

    let configuration: RealDataEvalConfiguration
    let provider: any InferenceProvider

    func run() async throws -> RealDataEvalResult {
        let questions = try loadQuestions()
        let relevance = try EvalRelevanceLabels.load(configuration.relevanceFile)
        return try await withPreparedIndex { index in
            try await PipelineClock.$pinned.withValue(configuration.now) {
                try await ask(questions, relevance: relevance, of: index)
            }
        }
    }

    /// Copies the data directory, prepares the copy, hands it to `body` and
    /// removes it. The data directory is only read.
    func withPreparedIndex<Output: Sendable>(
        _ body: (EvalPreparedIndex) async throws -> Output
    ) async throws -> Output {
        try checkDataDirectory()

        let cache = preparedCache()

        EvalWorkDirectory.sweepStale(in: configuration.workRoot)
        let workDirectory = try EvalWorkDirectory.create(in: configuration.workRoot)
        defer { try? FileManager.default.removeItem(at: workDirectory) }
        let reusesCache = cache?.isUsable == true
        let seed = reusesCache ? nil : cache?.seed(snapshotName: configuration.dataDirectory.lastPathComponent)
        if let cache, reusesCache {
            configuration.log("prepare: starting from prepared cache \(cache.key.digest)")
            if let state = cache.manifest?.state, !state.complete {
                configuration.log("prepare: prepared cache \(cache.key.digest) \(state.incompleteLine)")
            }
            try copyDataDirectory(from: cache.directory, to: workDirectory)
        } else if let seed {
            // Only the chunker versions differ: rechunk re-splits the kinds
            // whose rules changed, and embed fills in their new chunks.
            configuration.log("prepare: starting from prepared cache \(seed.digest) made under another chunker version")
            try copyDataDirectory(from: seed.directory, to: workDirectory)
        } else {
            try copyDataDirectory(from: configuration.dataDirectory, to: workDirectory)
        }

        let databaseURL = workDirectory.appendingPathComponent(Self.databaseFileName)
        let database = try MacBrainDatabase(url: databaseURL)
        let repository = LocalSourceRepository(
            fileURL: workDirectory.appendingPathComponent(Self.sourcesFileName),
            database: database
        )
        try await repository.bootstrap()
        guard !(await repository.allRecords()).isEmpty else {
            throw RealDataEvalSkip(description: "The MacBrain database copy has no connected sources.")
        }
        try await checkProvider()
        let preparation = try await prepare(
            database: database,
            repository: repository,
            databaseURL: databaseURL,
            workDirectory: workDirectory,
            cache: cache,
            reusesCache: reusesCache,
            seededFrom: seed?.digest
        )
        return try await body(EvalPreparedIndex(
            database: database,
            repository: repository,
            databaseURL: databaseURL,
            preparation: preparation
        ))
    }

    private func ask(
        _ questions: [EvalQuestion],
        relevance: EvalRelevanceLabels,
        of index: EvalPreparedIndex
    ) async throws -> RealDataEvalResult {
        let repository = index.repository
        let databaseURL = index.databaseURL
        let preparation = index.preparation

        // Counts and newest or oldest items are read from the copy the
        // questions run on, after preparation, so they hold for this index.
        let derived = try await EvalExpectationDeriver.resolve(
            questions,
            repository: repository,
            databaseURL: databaseURL
        )
        let plan = EvalQuestionPlan(questions: derived.questions, underivable: derived.underivable)
        guard plan.runnableCount > 0 else {
            throw RealDataEvalSkip(
                description: "No question could be run (\(plan.skipped.count) skipped)."
            )
        }

        let chatModel = configuration.chatModel
        let embeddingModel = configuration.embeddingModel
        let provider = provider
        let intentClassifier = configuration.intentClassifier
        // One responder and one sink per question: a responder cancelled by
        // the watchdog may emit its trace late, and that trace must never be
        // read as the next question's.
        let makeResponder: @Sendable (EvalTraceBox) -> StreamingChatResponder = { traces in
            StreamingChatResponder(
                // The blocks an answer cites, as the model saw them, are
                // scored too (`EvalFactBlock`).
                provider: EvalPromptRecordingProvider(base: provider) { traces.recordPromptBlocks($0) },
                repository: repository,
                selectedModel: { chatModel },
                selectedEmbeddingModel: { embeddingModel },
                fallback: LocalMockChatResponder(),
                retrievalTrace: { traces.record($0) },
                intentClassifier: intentClassifier
            )
        }

        var scores = [EvalQuestionScore]()
        let documentTitles = EvalDocumentTitles(databaseURL: databaseURL)
        var factLineReadFailures = 0
        for conversation in plan.conversations {
            var historyAfterTurn = [[ChatMessage]]()
            for turn in conversation.turns {
                let history = turn.parentTurn.map { historyAfterTurn[$0] } ?? []
                let outcome = await ask(
                    turn.question.question,
                    conversation: history,
                    makeResponder: makeResponder
                )
                // A fact line that cannot be read only makes the fact-block
                // rule stricter; the summary counts the questions it hit.
                let factLines: [String]
                do {
                    factLines = try EvalFactBlock.expectedFactLines(
                        for: turn.question,
                        databaseURL: databaseURL,
                        titles: documentTitles
                    )
                } catch {
                    factLines = []
                    factLineReadFailures += 1
                }
                var score = EvalScoring.score(turn.question, outcome: outcome, expectedFactLines: factLines)
                score.relevance = EvalRelevanceScore(
                    label: relevance.label(for: turn.question),
                    trace: outcome.trace
                )
                scores.append(score)
                historyAfterTurn.append(history + [
                    ChatMessage(role: .user, text: turn.question.question),
                    // The same grounding rule `ChatStore` applies.
                    ChatMessage(role: .assistant, text: outcome.answer)
                        .groundedAsAnswer(citedChunkIDs: outcome.citedChunkIDs, usedSourceIDs: outcome.usedSourceIDs),
                ])
            }
        }

        let report = EvalRunReport(
            generatedAt: .now,
            revision: configuration.revision,
            chatModel: chatModel,
            embeddingModel: embeddingModel,
            skipped: plan.skipped,
            questions: scores,
            preparation: preparation,
            factLineReadFailures: factLineReadFailures
        )
        return try write(report)
    }

    /// The questions file, once it is known to hold a runnable entry. The
    /// plan is built again after `derive` expectations are computed.
    private func loadQuestions() throws -> [EvalQuestion] {
        let path = configuration.questionsFile.path
        guard FileManager.default.fileExists(atPath: path) else {
            throw RealDataEvalSkip(
                description: "No questions file at \(path). See eval/README.md to create one."
            )
        }
        let questions = try EvalQuestionPlan.decode(Data(contentsOf: configuration.questionsFile))
        let plan = EvalQuestionPlan(questions: questions)
        guard plan.runnableCount > 0 else {
            throw RealDataEvalSkip(
                description: "The questions file has no filled entries (\(plan.skipped.count) skipped). Replace the TODO fields first."
            )
        }
        return questions
    }

    private func checkDataDirectory() throws {
        let database = configuration.dataDirectory.appendingPathComponent(Self.databaseFileName)
        let size = (try? FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int) ?? nil
        guard let size else {
            throw RealDataEvalSkip(description: "No MacBrain database at \(database.path).")
        }
        guard size > 0 else {
            throw RealDataEvalSkip(description: "The MacBrain database at \(database.path) is empty.")
        }
    }

    /// The prepared cache this run may use: only when preparation steps are
    /// requested with the cache on, and only where writing and pruning it can
    /// never touch the data directory (`preparedCacheRefusal`).
    private func preparedCache() -> EvalPreparedCache? {
        let options = configuration.preparation
        guard options.usesCache, !options.isEmpty, let root = configuration.preparedCacheRoot else {
            return nil
        }
        if let refusal = Self.preparedCacheRefusal(
            dataDirectory: configuration.dataDirectory,
            cacheRoot: root,
            liveDataDirectory: configuration.liveDataDirectory
        ) {
            configuration.log("prepare: prepared cache not used: \(refusal)")
            return nil
        }
        return EvalPreparedCache(
            key: .current(
                embeddingModel: configuration.embeddingModel,
                steps: options.steps,
                sourceFingerprint: EvalPreparedCacheKey.sourceFingerprint(of: configuration.dataDirectory),
                dataDirectory: configuration.dataDirectory
            ),
            root: root,
            snapshotName: configuration.dataDirectory.lastPathComponent
        )
    }

    /// Why the prepared cache must not be used for this data directory, or
    /// `nil` when it may:
    /// - the data directory is the app's live one (a copy per run would pile up);
    /// - the cache root is the data directory or inside it (cache writes
    ///   would land in the snapshot);
    /// - the data directory is a prepared copy, or inside one, under the
    ///   cache root (storing or pruning would replace or delete it).
    /// A snapshot that merely sits next to its prepared copies
    /// (`eval/snapshots/<name>` with root `eval/snapshots`) is fine.
    static func preparedCacheRefusal(
        dataDirectory: URL,
        cacheRoot: URL,
        liveDataDirectory: URL
    ) -> String? {
        let data = EvalPaths.standardized(dataDirectory)
        let root = EvalPaths.standardized(cacheRoot)
        if data == EvalPaths.standardized(liveDataDirectory) {
            return "the data directory is the app's live data directory; snapshot it into eval/snapshots/<name>/ to cache"
        }
        if EvalPaths.isSameOrInside(root, data) {
            return "the cache directory is the data directory or inside it"
        }
        if EvalPaths.isSameOrInside(data, root), data != root {
            let firstComponent = data.dropFirst(root.count).split(separator: "/").first.map(String.init) ?? ""
            if firstComponent.contains("-prepared-") || firstComponent.hasPrefix(".") {
                return "the data directory is a prepared copy, or inside one, in the cache directory"
            }
        }
        return nil
    }

    /// Runs the requested steps on the working copy, stores it in the cache
    /// when that is on and the steps changed something, and counts coverage.
    private func prepare(
        database: MacBrainDatabase,
        repository: LocalSourceRepository,
        databaseURL: URL,
        workDirectory: URL,
        cache: EvalPreparedCache?,
        reusesCache: Bool,
        seededFrom: String? = nil
    ) async throws -> EvalPreparationReport {
        let options = configuration.preparation
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: configuration.embeddingModel)
        var report = EvalPreparationReport(indexIdentifier: identifier)
        report.steps = options.steps
        report.cacheKey = cache?.key.digest
        report.cacheReused = reusesCache
        report.cacheSeededFrom = seededFrom
        if reusesCache {
            report.reusedCache = cache?.manifest?.state
        }

        if options.steps.contains(.embed) {
            try await checkEmbeddingModel()
        }
        let preparer = EvalIndexPreparer(
            database: database,
            repository: repository,
            databaseURL: databaseURL,
            provider: provider,
            embeddingModel: configuration.embeddingModel,
            options: options,
            log: configuration.log
        )
        for step in options.steps {
            switch step {
            case .rechunk: report.rechunk = try await preparer.rechunk()
            case .embed: report.embed = try await preparer.embed()
            }
        }
        report.coverage = try await EvalIndexPreparer.coverage(
            database: database,
            indexIdentifier: identifier,
            databaseURL: databaseURL
        )
        let total = EvalConnectorCoverage.total(report.coverage)
        if options.steps.contains(.embed), total.pendingChunks > 0 {
            configuration.log(
                "prepare: coverage incomplete (\(total.coveragePercent)%) — stopReason \(report.embed?.stopReason.rawValue ?? "none")"
            )
        }
        let rebuilt = report.coverage.filter(\.rebuiltByConnectorOnRelaunch).map(\.connector)
        if !options.isEmpty, !rebuilt.isEmpty {
            configuration.log(
                "prepare: \(rebuilt.joined(separator: ", ")) are rebuilt by their connector on relaunch; their numbers describe the re-chunked old documents"
            )
        }

        let changed = (report.rechunk?.sources ?? 0) > 0 || (report.embed?.embeddedChunks ?? 0) > 0
        if let cache, !reusesCache || changed {
            // The questions still run on the prepared copy if the cache
            // cannot be written; the next run then prepares again.
            do {
                try cache.store(
                    workDirectory: workDirectory,
                    coverage: report.coverage,
                    complete: total.pendingChunks == 0,
                    stopReason: report.embed?.stopReason.rawValue
                )
                configuration.log("prepare: stored prepared cache \(cache.key.digest)")
                let removed = EvalPreparedCache.prune(
                    root: cache.directory.deletingLastPathComponent(),
                    snapshotName: configuration.dataDirectory.lastPathComponent,
                    keeping: configuration.preparedCacheEntriesKept
                )
                if removed > 0 {
                    configuration.log("prepare: removed \(removed) older prepared copies of this snapshot")
                }
            } catch {
                configuration.log("prepare: could not store prepared cache \(cache.key.digest): \(error)")
            }
        }
        return report
    }

    private func checkEmbeddingModel() async throws {
        let wanted = EmbeddingModelConfiguration.canonicalName(of: configuration.embeddingModel)
        guard case let .ready(models) = await provider.status(),
              models.contains(where: { EmbeddingModelConfiguration.canonicalName(of: $0.name) == wanted }) else {
            throw RealDataEvalSkip(
                description: "MACBRAIN_EVAL_PREPARE includes embed, but \(configuration.embeddingModel) is not installed in Ollama at 127.0.0.1."
            )
        }
    }

    private func copyDataDirectory(from sourceDirectory: URL, to destination: URL) throws {
        try EvalDatabaseSnapshot.copy(
            from: sourceDirectory.appendingPathComponent(Self.databaseFileName),
            to: destination.appendingPathComponent(Self.databaseFileName)
        )
        let sources = sourceDirectory.appendingPathComponent(Self.sourcesFileName)
        if FileManager.default.fileExists(atPath: sources.path) {
            try FileManager.default.copyItem(
                at: sources,
                to: destination.appendingPathComponent(Self.sourcesFileName)
            )
        }
    }

    private func checkProvider() async throws {
        guard case let .ready(models) = await provider.status(),
              models.contains(where: { $0.name == configuration.chatModel }) else {
            throw RealDataEvalSkip(
                description: "Ollama at 127.0.0.1 is not ready or \(configuration.chatModel) is not installed."
            )
        }
    }

    private func ask(
        _ prompt: String,
        conversation: [ChatMessage],
        makeResponder: @Sendable (EvalTraceBox) -> StreamingChatResponder
    ) async -> EvalAnswerOutcome {
        let traces = EvalTraceBox()
        let grounding = AnswerGroundingRecorder()
        let responder = makeResponder(traces)
        let request = ChatRequest(question: prompt, conversation: conversation, grounding: grounding)
        let startedAt = ContinuousClock.now
        let collector = Task {
            var answer = ""
            do {
                for try await token in responder.stream(request) {
                    answer.append(token)
                }
            } catch {
                // The trace records the failure terminal; keep any partial text.
            }
            return answer
        }
        let timeout = configuration.questionTimeout
        let watchdog = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return false
            }
            collector.cancel()
            return true
        }
        let answer = await collector.value
        let latency = startedAt.duration(to: .now)
        watchdog.cancel()
        let timedOut = await watchdog.value
        if timedOut {
            await traces.waitForTrace(upTo: configuration.traceGracePeriod)
        }
        return EvalAnswerOutcome(
            trace: traces.last,
            answer: answer,
            terminalOverride: timedOut ? "timeout" : nil,
            latency: latency,
            citedChunkIDs: grounding.chunkIDs,
            usedSourceIDs: grounding.sourceIDs,
            promptBlocks: traces.promptBlocks
        )
    }

    private func write(_ report: EvalRunReport) throws -> RealDataEvalResult {
        try FileManager.default.createDirectory(
            at: configuration.resultsDirectory,
            withIntermediateDirectories: true
        )
        let stem = EvalReportRenderer.fileStem(generatedAt: report.generatedAt, revision: report.revision)
        let markdownURL = configuration.resultsDirectory.appendingPathComponent(stem + ".md")
        let jsonURL = configuration.resultsDirectory.appendingPathComponent(stem + ".json")
        try Data(EvalReportRenderer.markdown(report).utf8).write(to: markdownURL, options: .atomic)
        try EvalReportRenderer.json(report).write(to: jsonURL, options: .atomic)
        return RealDataEvalResult(report: report, markdownURL: markdownURL, jsonURL: jsonURL)
    }
}

/// In-memory trace sink for one question, with the source blocks of its
/// last chat request that carried any.
final class EvalTraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var traces = [RetrievalTrace]()
    private var blocks = [String: EvalPromptBlock]()

    func record(_ trace: RetrievalTrace) {
        lock.withLock { traces.append(trace) }
    }

    /// A later request replaces an earlier one: an over-long prompt is
    /// retried with fewer blocks, and the corrective request repeats them.
    func recordPromptBlocks(_ blocks: [String: EvalPromptBlock]) {
        lock.withLock { self.blocks = blocks }
    }

    var promptBlocks: [String: EvalPromptBlock] {
        lock.withLock { blocks }
    }

    var last: RetrievalTrace? {
        lock.withLock { traces.last }
    }

    /// Returns once a trace has been recorded or `duration` has passed.
    func waitForTrace(upTo duration: Duration) async {
        let deadline = ContinuousClock.now + duration
        while last == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// The temporary directory holding one run's copy of the data directory.
/// The copy is personal data, so a run removes it when it ends and the next
/// run removes whatever a crashed run left behind.
enum EvalWorkDirectory {
    static let prefix = "macbrain-eval-"
    /// A directory without an owner process ID in its name (written by an
    /// earlier harness version) counts as abandoned after this long.
    static let unownedMaximumAge: TimeInterval = 6 * 60 * 60

    /// Creates `macbrain-eval-<pid>-<uuid>`, readable by the user only.
    static func create(in root: URL) throws -> URL {
        let directory = root.appendingPathComponent(
            "\(prefix)\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    /// Removes work directories whose owning process is gone. Directories of
    /// live processes (a concurrent run) and anything not named like a work
    /// directory are left alone.
    static func sweepStale(
        in root: URL,
        now: Date = .now,
        isProcessAlive: (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }
    ) {
        let fileManager = FileManager.default
        let names = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            let suffix = String(name.dropFirst(prefix.count))
            let isStale: Bool
            if UUID(uuidString: suffix) != nil {
                let created = (try? fileManager.attributesOfItem(atPath: directory.path)[.creationDate]) as? Date
                isStale = created.map { now.timeIntervalSince($0) > unownedMaximumAge } ?? false
            } else if let separator = suffix.firstIndex(of: "-"),
                      let owner = Int32(suffix[..<separator]),
                      UUID(uuidString: String(suffix[suffix.index(after: separator)...])) != nil {
                isStale = !isProcessAlive(owner)
            } else {
                isStale = false
            }
            if isStale { try? fileManager.removeItem(at: directory) }
        }
    }
}
