import Foundation
@testable import NotchBrain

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
}

struct RealDataEvalResult: Sendable {
    let report: EvalRunReport
    let markdownURL: URL
    let jsonURL: URL
}

/// Runs the production answer pipeline (without the response cache) over a
/// copy of a NotchBrain data directory and scores it against the questions
/// file. Never prints or writes answer text, titles, or evidence.
struct RealDataEvalRunner {
    static let databaseFileName = "macbrain.sqlite"
    static let sourcesFileName = "local-sources.json"

    let configuration: RealDataEvalConfiguration
    let provider: any InferenceProvider

    func run() async throws -> RealDataEvalResult {
        let plan = try loadPlan()
        try checkDataDirectory()

        EvalWorkDirectory.sweepStale(in: configuration.workRoot)
        let workDirectory = try EvalWorkDirectory.create(in: configuration.workRoot)
        defer { try? FileManager.default.removeItem(at: workDirectory) }
        try copyDataDirectory(to: workDirectory)

        let database = try NotchBrainDatabase(
            url: workDirectory.appendingPathComponent(Self.databaseFileName)
        )
        let repository = LocalSourceRepository(
            fileURL: workDirectory.appendingPathComponent(Self.sourcesFileName),
            database: database
        )
        try await repository.bootstrap()
        guard !(await repository.allRecords()).isEmpty else {
            throw RealDataEvalSkip(description: "The NotchBrain database copy has no connected sources.")
        }
        try await checkProvider()

        let chatModel = configuration.chatModel
        let embeddingModel = configuration.embeddingModel
        let provider = provider
        // One responder and one sink per question: a responder cancelled by
        // the watchdog may emit its trace late, and that trace must never be
        // read as the next question's.
        let makeResponder: @Sendable (EvalTraceBox) -> StreamingChatResponder = { traces in
            StreamingChatResponder(
                provider: provider,
                repository: repository,
                selectedModel: { chatModel },
                selectedEmbeddingModel: { embeddingModel },
                fallback: LocalMockChatResponder(),
                retrievalTrace: { traces.record($0) }
            )
        }

        var scores = [EvalQuestionScore]()
        for conversation in plan.conversations {
            var historyAfterTurn = [[ChatMessage]]()
            for turn in conversation.turns {
                let history = turn.parentTurn.map { historyAfterTurn[$0] } ?? []
                let outcome = await ask(
                    turn.question.question,
                    conversation: history,
                    makeResponder: makeResponder
                )
                scores.append(EvalScoring.score(turn.question, outcome: outcome))
                historyAfterTurn.append(history + [
                    ChatMessage(role: .user, text: turn.question.question),
                    Self.assistantMessage(outcome.answer, citedChunkIDs: outcome.citedChunkIDs),
                ])
            }
        }

        let report = EvalRunReport(
            generatedAt: .now,
            revision: configuration.revision,
            chatModel: chatModel,
            embeddingModel: embeddingModel,
            skipped: plan.skipped,
            questions: scores
        )
        return try write(report)
    }

    private func loadPlan() throws -> EvalQuestionPlan {
        let path = configuration.questionsFile.path
        guard FileManager.default.fileExists(atPath: path) else {
            throw RealDataEvalSkip(
                description: "No questions file at \(path). See eval/README.md to create one."
            )
        }
        let plan = EvalQuestionPlan(
            questions: try EvalQuestionPlan.decode(Data(contentsOf: configuration.questionsFile))
        )
        guard plan.runnableCount > 0 else {
            throw RealDataEvalSkip(
                description: "The questions file has no filled entries (\(plan.skipped.count) skipped). Replace the TODO fields first."
            )
        }
        return plan
    }

    private func checkDataDirectory() throws {
        let database = configuration.dataDirectory.appendingPathComponent(Self.databaseFileName)
        let size = (try? FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int) ?? nil
        guard let size else {
            throw RealDataEvalSkip(description: "No NotchBrain database at \(database.path).")
        }
        guard size > 0 else {
            throw RealDataEvalSkip(description: "The NotchBrain database at \(database.path) is empty.")
        }
    }

    private func copyDataDirectory(to destination: URL) throws {
        try EvalDatabaseSnapshot.copy(
            from: configuration.dataDirectory.appendingPathComponent(Self.databaseFileName),
            to: destination.appendingPathComponent(Self.databaseFileName)
        )
        let sources = configuration.dataDirectory.appendingPathComponent(Self.sourcesFileName)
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
            citedChunkIDs: grounding.chunkIDs
        )
    }

    /// Mirrors `ChatStore`: an assistant turn is grounded by the citation IDs
    /// listed in its rendered Sources section and, when it lists any, by the
    /// index chunks the responder reported for them.
    private static func assistantMessage(_ answer: String, citedChunkIDs: [UUID]) -> ChatMessage {
        var seen = Set<String>()
        let grounding = ChatCitationCard.parse(from: answer)
            .map(\.citationID)
            .filter { seen.insert($0).inserted }
        return ChatMessage(
            role: .assistant,
            text: answer,
            groundingSourceIDs: grounding,
            groundingChunkIDs: grounding.isEmpty ? [] : citedChunkIDs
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

/// In-memory trace sink for one question.
final class EvalTraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var traces = [RetrievalTrace]()

    func record(_ trace: RetrievalTrace) {
        lock.withLock { traces.append(trace) }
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
    static let prefix = "notchbrain-eval-"
    /// A directory without an owner process ID in its name (written by an
    /// earlier harness version) counts as abandoned after this long.
    static let unownedMaximumAge: TimeInterval = 6 * 60 * 60

    /// Creates `notchbrain-eval-<pid>-<uuid>`, readable by the user only.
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
