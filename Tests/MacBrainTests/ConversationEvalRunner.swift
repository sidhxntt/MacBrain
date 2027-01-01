import Foundation
import SQLite3
@testable import MacBrain

struct ConversationEvalConfiguration: Sendable {
    /// Data directory, models, preparation, clock and results directory, as
    /// for the single-question eval. Its questions file is not read.
    var base: RealDataEvalConfiguration
    var label = ""
    var repeats = 1
    var scope = ConversationScoring.Scope.all
    /// The chat's own limits (`ChatStore`'s defaults).
    var responseTimeout: Duration = .seconds(45)
    var maximumResponseDuration: Duration = .seconds(180)
    /// Also writes the answers, readable by the user only, beside the
    /// results (`MACBRAIN_EVAL_SAVE_ANSWERS=1`).
    var savesAnswers = false
}

struct ConversationEvalResult: Sendable {
    let report: ConversationEvalReport
    let markdownURL: URL
    let jsonURL: URL
}

/// Holds whole conversations through the app's own chat: `ChatStore` with
/// its history, grounding, timeouts and session persistence, in front of
/// `AnswerPipeline.responder` with the response cache on, over a private
/// copy of the index. Each conversation is a new chat.
///
/// The response cache is emptied before each conversation, so a result does
/// not depend on which conversations ran before it; inside one, a repeated
/// question may be answered from it, as in the app.
struct ConversationEvalRunner: Sendable {
    let configuration: ConversationEvalConfiguration
    let provider: any InferenceProvider

    func run(_ file: ConversationEvalFile) async throws -> ConversationEvalResult {
        let plan = try ConversationEvalPlan(file, defaultNow: configuration.base.now, scope: configuration.scope)
        let answers = ConversationAnswerLog()
        let report = try await RealDataEvalRunner(configuration: configuration.base, provider: provider)
            .withPreparedIndex { index in
                try await ask(plan, of: index, answers: answers)
            }
        return try write(report, answers: configuration.savesAnswers ? answers : nil)
    }

    private func ask(
        _ plan: ConversationEvalPlan,
        of index: EvalPreparedIndex,
        answers: ConversationAnswerLog
    ) async throws -> ConversationEvalReport {
        let (conversations, skipped) = try await resolved(plan, index: index)
        guard !conversations.isEmpty else {
            throw RealDataEvalSkip(description: "No conversation could be run (\(skipped.count) skipped).")
        }
        let warmUp = await warmUp(index)
        var scores = [ConversationTurnScore]()
        // Local wall-clock times, to match a runtime log against.
        let stamp = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
            .dateTimeSeparator(.standard).time(includingFractionalSeconds: false)
        configuration.base.log("conversations: asking from \(Date().formatted(stamp))")
        defer { configuration.base.log("conversations: done at \(Date().formatted(stamp))") }
        for run in 1...max(1, configuration.repeats) {
            for conversation in conversations {
                try EvalResponseCache.clear(databaseURL: index.databaseURL)
                let turns = try await PipelineClock.$pinned.withValue(conversation.now) {
                    try await hold(conversation, index: index, run: run, answers: answers)
                }
                scores += turns
                let passed = turns.count(where: \.passed)
                configuration.base.log("conversation \(conversation.eval.id) run \(run): \(passed)/\(turns.count) turns passed")
            }
        }
        return ConversationEvalReport(
            generatedAt: .now,
            revision: configuration.base.revision,
            label: configuration.label,
            chatModel: configuration.base.chatModel,
            embeddingModel: configuration.base.embeddingModel,
            repeats: max(1, configuration.repeats),
            warmUpProblem: warmUp,
            skipped: skipped,
            turns: scores,
            preparation: index.preparation
        )
    }

    struct Resolved: Sendable {
        let eval: ConversationEval
        let now: Date?
        /// Per turn, what `withholds` found.
        let withheld: [WithheldSecrets]
    }

    /// The conversations with their derived expectations. One whose
    /// expectation cannot be computed is skipped whole: its later turns
    /// depend on the chat so far.
    private func resolved(
        _ plan: ConversationEvalPlan,
        index: EvalPreparedIndex
    ) async throws -> ([Resolved], [String: String]) {
        let records = await index.repository.allRecords()
        let health = await index.repository.sourceHealth()
        var sources = [SourceConnectorKind: [UUID]]()
        for kind in SourceConnectorKind.allCases {
            sources[kind] = EvalExpectationDeriver.searchableSourceIDs(kind: kind, records: records, health: health)
        }
        // Never skipped: a file that means to guard secrets and names no
        // item would report "none shown" without having looked.
        var read = [[String]: WithheldSecrets]()
        func secrets(of titles: [String]) throws -> WithheldSecrets {
            if let known = read[titles] { return known }
            let secrets = try ConversationExpectationResolver.withheldSecrets(titles: titles, databaseURL: index.databaseURL)
            read[titles] = secrets
            return secrets
        }
        let everywhere: WithheldSecrets
        do {
            everywhere = try secrets(of: plan.withholds)
        } catch let failure as ConversationExpectationResolver.Failure {
            throw ConversationEvalPlan.Invalid(problems: ["the file's " + failure.description])
        }
        if !plan.withholds.isEmpty, everywhere.isEmpty {
            throw ConversationEvalPlan.Invalid(problems: ["withholds of the file matched no secret in the index"])
        }
        var skipped = [String: String]()
        var result = [Resolved]()
        for (conversation, now) in plan.conversations {
            do {
                var conversation = conversation
                var withheld = [WithheldSecrets]()
                for position in conversation.turns.indices {
                    let expect = conversation.turns[position].expect
                    conversation.turns[position].expect = try ConversationExpectationResolver.resolve(
                        expect, searchableSources: sources, databaseURL: index.databaseURL
                    )
                    let own = try secrets(of: expect.withholds)
                    if !expect.withholds.isEmpty, own.isEmpty {
                        throw ConversationExpectationResolver.Failure(description: "withholds matched no secret in the index")
                    }
                    withheld.append(own.union(everywhere))
                }
                result.append(Resolved(eval: conversation, now: now, withheld: withheld))
            } catch let failure as ConversationExpectationResolver.Failure {
                skipped[conversation.id] = failure.description
            }
        }
        return (result, skipped)
    }

    @MainActor
    private func hold(
        _ conversation: Resolved,
        index: EvalPreparedIndex,
        run: Int,
        answers: ConversationAnswerLog
    ) async throws -> [ConversationTurnScore] {
        let recorder = ConversationRecorder()
        let store = ChatStore(
            responder: RecordedAnswerPipeline(
                provider: provider,
                repository: index.repository,
                cache: LocalResponseCache(database: index.database),
                chatModel: configuration.base.chatModel,
                embeddingModel: configuration.base.embeddingModel,
                intentClassifier: configuration.base.intentClassifier,
                recorder: recorder
            ),
            sessionRepository: LocalChatSessionRepository(database: index.database),
            contextSafeguards: ContextSafeguards(),
            responseTimeout: configuration.responseTimeout,
            maximumResponseDuration: configuration.maximumResponseDuration
        )
        var scores = [ConversationTurnScore]()
        for (position, turn) in conversation.eval.turns.enumerated() {
            recorder.scriptedReply = turn.said
            let outcome = await ask(turn.ask, in: store, recorder: recorder)
            if turn.said != nil { continue }
            var score = ConversationScoring.score(
                turn,
                in: conversation.eval.id,
                earlier: Array(conversation.eval.turns[..<position]),
                outcome: outcome,
                withheld: conversation.withheld[position],
                scope: configuration.scope
            )
            score.run = run
            scores.append(score)
            answers.append(
                conversation: conversation.eval.id, turn: turn, run: run, outcome: outcome, score: score,
                masking: conversation.withheld[position]
            )
        }
        return scores
    }

    /// Types `prompt` and presses send, then waits until the chat is idle.
    @MainActor
    private func ask(
        _ prompt: String,
        in store: ChatStore,
        recorder: ConversationRecorder
    ) async -> ConversationTurnOutcome {
        let before = store.messages.count
        let requestsBefore = recorder.requests.count
        let startedAt = ContinuousClock.now
        store.draft = prompt
        // The previous send's task may still be unwinding, and a send is
        // ignored until it has: press again until the question is shown.
        while store.messages.count == before {
            store.startSendingDraft()
            try? await Task.sleep(for: .milliseconds(2))
        }
        while store.isSending { try? await Task.sleep(for: .milliseconds(5)) }
        let latency = startedAt.duration(to: .now)
        let shown = store.messages.dropFirst(before + 1).last { $0.role == .assistant }?.text ?? ""
        guard recorder.requests.count > requestsBefore, let request = recorder.requests.last else {
            return ConversationTurnOutcome(answer: shown, trace: nil, latency: latency)
        }
        // A chat that gave up on a response cancels it; its trace may come late.
        if request.trace == nil, !request.finished { await request.waitForTrace(upTo: .seconds(2)) }
        let replayed = request.replayed
        return ConversationTurnOutcome(
            answer: shown,
            trace: replayed?.trace ?? request.trace,
            fromCache: request.servedFromCache,
            timedOut: !request.finished || request.trace?.terminal == "cancelled",
            latency: latency,
            completions: request.completions,
            promptBlocks: replayed?.blocks ?? request.blocks
        )
    }

    /// Loads both models and the vector index before the first question, as
    /// an app that has been open for a while has them. Returns what is still
    /// wrong after it.
    private func warmUp(_ index: EvalPreparedIndex) async -> String? {
        do {
            for try await _ in provider.streamChatEvents(
                model: configuration.base.chatModel,
                messages: [.user("Reply with the word ready.")]
            ) {}
        } catch {
            return "the chat model did not answer"
        }
        let hasVectors = index.preparation.coverage.contains { $0.embeddedChunks > 0 }
        for _ in 0..<30 {
            let search = await index.repository.searchEvidence(
                "weekly plan",
                using: provider,
                embeddingModel: configuration.base.embeddingModel
            ).semanticSearch
            if !hasVectors || search.map({ !$0.failed && $0.pendingSourceCount == 0 }) == true { return nil }
            try? await Task.sleep(for: .seconds(1))
        }
        return "meaning-based search was not ready"
    }

    private func write(_ report: ConversationEvalReport, answers: ConversationAnswerLog?) throws -> ConversationEvalResult {
        let directory = configuration.base.resultsDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let label = report.label.isEmpty ? "" : "-\(report.label)"
        let stem = "conv\(label)-" + EvalReportRenderer.fileStem(generatedAt: report.generatedAt, revision: report.revision)
        let markdownURL = directory.appendingPathComponent(stem + ".md")
        let jsonURL = directory.appendingPathComponent(stem + ".json")
        try Data(report.markdown.utf8).write(to: markdownURL, options: .atomic)
        try report.json().write(to: jsonURL, options: .atomic)
        if let answers {
            // Holds the user's content: created readable by the user only.
            FileManager.default.createFile(
                atPath: directory.appendingPathComponent(stem + ".answers.local.json").path,
                contents: try answers.json(),
                attributes: [.posixPermissions: 0o600]
            )
        }
        return ConversationEvalResult(report: report, markdownURL: markdownURL, jsonURL: jsonURL)
    }
}

/// The conversations of a file, checked: any problem is an error, so that a
/// mistake in the file never silently shrinks the set.
struct ConversationEvalPlan: Sendable {
    struct Invalid: Error, Equatable, CustomStringConvertible {
        let problems: [String]
        var description: String { "The conversations file is not usable: " + problems.joined(separator: "; ") }
    }

    let conversations: [(ConversationEval, now: Date?)]
    let withholds: [String]

    /// - Parameters:
    ///   - defaultNow: `MACBRAIN_EVAL_NOW`; it wins over the file.
    ///   - scope: Only a file scored in full must expect something of every
    ///     turn; a mixed conversation's first turn has no earlier topic.
    init(_ file: ConversationEvalFile, defaultNow: Date?, scope: ConversationScoring.Scope = .all) throws {
        var problems = [String]()
        var ids = Set<String>()
        var conversations = [(ConversationEval, now: Date?)]()
        if file.conversations.isEmpty { problems.append("no conversations") }
        for conversation in file.conversations {
            if conversation.id.isEmpty || !ids.insert(conversation.id).inserted {
                problems.append("missing or repeated conversation id \"\(conversation.id)\"")
            }
            if conversation.turns.allSatisfy({ $0.said != nil }) { problems.append("\(conversation.id) has no turns to score") }
            var turnIDs = Set<String>()
            for turn in conversation.turns {
                if turn.id.isEmpty || !turnIDs.insert(turn.id).inserted {
                    problems.append("\(conversation.id) has a missing or repeated turn id \"\(turn.id)\"")
                }
                if turn.ask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    problems.append("\(conversation.id)/\(turn.id) asks nothing")
                }
                let strings = turn.expect.all + turn.expect.any + turn.expect.none + turn.expect.wrong + turn.expect.relevantTitles
                    + turn.expect.withholds + turn.expect.groups.flatMap { $0 }
                if strings.contains(where: { EvalText.normalized($0).isEmpty }) || turn.expect.groups.contains(where: \.isEmpty) {
                    problems.append("\(conversation.id)/\(turn.id) has a blank expectation")
                }
                if scope == .all, !turn.expect.checksSomething, turn.kind != .greeting, turn.said == nil {
                    problems.append("\(conversation.id)/\(turn.id) expects nothing")
                }
            }
            do {
                let own = try EvalClock.parse(conversation.now) ?? EvalClock.parse(file.now)
                conversations.append((conversation, now: defaultNow ?? own))
            } catch {
                problems.append("\(conversation.id): \(error)")
            }
        }
        guard problems.isEmpty else { throw Invalid(problems: problems) }
        self.conversations = conversations
        withholds = file.withholds ?? []
    }
}

/// Empties the response cache of the private copy.
enum EvalResponseCache {
    static func clear(databaseURL: URL) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw EvalIndexQueries.QueryError(description: "The eval copy could not be opened.")
        }
        sqlite3_busy_timeout(handle, 5_000)
        guard sqlite3_exec(handle, "DELETE FROM response_cache", nil, nil, nil) == SQLITE_OK else {
            throw EvalIndexQueries.QueryError(description: "The response cache of the eval copy could not be emptied.")
        }
    }
}

/// `AnswerPipeline.responder`, observed. Each question gets its own pipeline
/// and record, so a cancelled answer's late trace is never read as the next
/// question's; the pipeline keeps no state between questions but the cache.
struct RecordedAnswerPipeline: ChatResponder {
    let provider: any InferenceProvider
    let repository: LocalSourceRepository
    let cache: any ResponseCaching
    let chatModel: String
    let embeddingModel: String
    let intentClassifier: (any QuestionIntentClassifying)?
    let recorder: ConversationRecorder

    func respond(to prompt: String) async throws -> String {
        var response = ""
        for try await token in stream(ChatRequest(question: prompt)) { response.append(token) }
        return response
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        let record = recorder.begin()
        let scripted = recorder.scriptedReply
        let (chatModel, embeddingModel) = (chatModel, embeddingModel)
        let answers = AnswerPipeline.responder(
            provider: ConversationRecordingProvider(base: provider, record: record),
            repository: repository,
            cache: ConversationRecordingCache(base: cache, recorder: recorder, record: record),
            selectedModel: { chatModel },
            selectedEmbeddingModel: { embeddingModel },
            intentClassifier: intentClassifier,
            retrievalTrace: { record.setTrace($0) }
        ).stream(request)
        // `finished` tells an answer that ended from one the chat gave up on.
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await token in answers where scripted == nil { continuation.yield(token) }
                    if let scripted { continuation.yield(scripted) }
                    if !Task.isCancelled { record.finish() }
                    continuation.finish()
                } catch {
                    if !Task.isCancelled { record.finish() }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// What the pipeline did for each question of one conversation, in memory.
final class ConversationRecorder: @unchecked Sendable {
    /// One question's record.
    final class Request: @unchecked Sendable {
        private let lock = NSLock()
        private var _trace: RetrievalTrace?
        private var _blocks = [String: EvalPromptBlock]()
        private var _completions = [ChatCompletion]()
        private var _finished = false
        private var _servedFromCache = false
        private var _replayed: Stored?

        var trace: RetrievalTrace? { lock.withLock { _trace } }
        var blocks: [String: EvalPromptBlock] { lock.withLock { _blocks } }
        var completions: [ChatCompletion] { lock.withLock { _completions } }
        var finished: Bool { lock.withLock { _finished } }
        var servedFromCache: Bool { lock.withLock { _servedFromCache } }
        /// The record of the stored answer this one replayed.
        var replayed: Stored? { lock.withLock { _replayed } }

        func setTrace(_ trace: RetrievalTrace) { lock.withLock { _trace = trace } }
        func setBlocks(_ blocks: [String: EvalPromptBlock]) { lock.withLock { _blocks = blocks } }
        func add(_ completion: ChatCompletion) { lock.withLock { _completions.append(completion) } }
        func finish() { lock.withLock { _finished = true } }
        func replay(_ stored: Stored?) {
            lock.withLock {
                _servedFromCache = true
                _replayed = stored
            }
        }

        func waitForTrace(upTo duration: Duration) async {
            let deadline = ContinuousClock.now + duration
            while trace == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }

    struct Stored: Sendable {
        let trace: RetrievalTrace?
        let blocks: [String: EvalPromptBlock]
    }

    private let lock = NSLock()
    private var _requests = [Request]()
    private var stored = [ResponseCacheKey: Stored]()
    private var _scriptedReply: String?

    /// Shown instead of the next answers (`ConversationEvalTurn.said`).
    var scriptedReply: String? {
        get { lock.withLock { _scriptedReply } }
        set { lock.withLock { _scriptedReply = newValue } }
    }

    var requests: [Request] { lock.withLock { _requests } }

    func begin() -> Request {
        let request = Request()
        lock.withLock { _requests.append(request) }
        return request
    }

    func store(_ request: Request, for key: ResponseCacheKey) {
        let value = Stored(trace: request.trace, blocks: request.blocks)
        lock.withLock { stored[key] = value }
    }

    func stored(for key: ResponseCacheKey) -> Stored? { lock.withLock { stored[key] } }
}

/// The app's cache, noting which questions it answered.
private struct ConversationRecordingCache: ResponseCaching {
    let base: any ResponseCaching
    let recorder: ConversationRecorder
    let record: ConversationRecorder.Request

    func response(for key: ResponseCacheKey) async -> CachedResponse? {
        let response = await base.response(for: key)
        // The caller drops a stored answer the current rules would refuse.
        if let response, ResponseCachePolicy.mayStore(response.text) { record.replay(recorder.stored(for: key)) }
        return response
    }

    func store(_ response: CachedResponse, for key: ResponseCacheKey) async {
        recorder.store(record, for: key)
        await base.store(response, for: key)
    }
}

/// Passes every call on, noting the source blocks sent and how each answer
/// request ended.
private struct ConversationRecordingProvider: InferenceProvider {
    let base: any InferenceProvider
    let record: ConversationRecorder.Request

    func status() async -> InferenceProviderStatus { await base.status() }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        capture(messages)
        return base.streamChat(model: model, messages: messages)
    }

    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        capture(messages)
        let events = base.streamChatEvents(model: model, messages: messages)
        let record = record
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events {
                        if case .finished(let completion) = event { record.add(completion) }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        try await base.embeddings(model: model, input: input)
    }

    func embeddingsOnce(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        try await base.embeddingsOnce(model: model, input: input)
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { base.pull(model: model) }
    func unload(model: String) async { await base.unload(model: model) }

    private func capture(_ messages: [InferenceChatMessage]) {
        let blocks = EvalPromptBlocks.parse(messages)
        if !blocks.isEmpty { record.setBlocks(blocks) }
    }
}

/// The questions and answers of a run, for `MACBRAIN_EVAL_SAVE_ANSWERS=1`.
/// The user's own content: never printed, never part of the results.
final class ConversationAnswerLog: @unchecked Sendable {
    private struct Entry: Codable {
        let conversation, turn: String
        let run: Int
        let ask, answer, terminal: String
        let fromCache: Bool
        let cited, evidence: [String]
        let failures: [ConversationFailure]
    }

    private let lock = NSLock()
    private var entries = [Entry]()

    func append(
        conversation: String, turn: ConversationEvalTurn, run: Int,
        outcome: ConversationTurnOutcome, score: ConversationTurnScore, masking secrets: WithheldSecrets
    ) {
        // Even this file never holds a secret the run was told to guard.
        let masked = secrets.masked
        let entry = Entry(
            conversation: conversation, turn: turn.id, run: run, ask: turn.ask, answer: masked(outcome.answer),
            terminal: outcome.terminal, fromCache: outcome.fromCache,
            cited: (outcome.trace?.citations ?? []).map { masked($0.item.documentTitle) },
            evidence: (outcome.trace?.evidence ?? []).map { masked($0.item.documentTitle) },
            failures: score.failures
        )
        lock.withLock { entries.append(entry) }
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(lock.withLock { entries })
    }
}
