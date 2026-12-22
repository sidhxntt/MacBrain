import CryptoKit
import Foundation
import Testing
@testable import NotchBrain

@Suite("Response cache policy")
struct ResponseCachePolicyTests {
    // MARK: Date-dependent questions

    @Test(arguments: [
        "What's due tomorrow?",
        "What meetings do I have today",
        "What did I write yesterday?",
        "What's happening right now?",
        "Show my events this week",
        "What is my next event?",
        "When is my next meeting with Ana?",
        "Notes from last month about the budget",
        "Anything planned for next year?",
        "What was decided in the past week?",
        "What's on Friday?",
        "Do I have anything on saturdays",
        "Upcoming deadlines for the launch",
        "Which reminders are overdue?",
        "The latest email from Ana",
        "My newest notes",
        "Recent messages from the plumber",
        "What did I save recently?",
        "Plans for the weekend",
        "What do I have tonight?",
        "Today's agenda",
    ])
    func dateDependentQuestionIsRecognised(_ question: String) {
        #expect(ResponseCachePolicy.dependsOnCurrentDate(question))
    }

    @Test(arguments: [
        "What did we decide about the roadmap?",
        "Summarize the plan",
        "Who knows the wifi password policy?",
        "What is Kubernetes?",
        "What are the next steps in the launch plan?",
        "What did Harbor Plumbing quote for the kitchen sink?",
        "Explain black holes",
        "List the last items in the packing list",
    ])
    func questionWithoutRelativeDateIsNot(_ question: String) {
        #expect(!ResponseCachePolicy.dependsOnCurrentDate(question))
    }

    @Test
    func connectorOperationsMeasuredFromNowDependOnTheDate() {
        #expect(ResponseCachePolicy.dependsOnCurrentDate(ConnectorQueryOperation.nextEvent))
        #expect(ResponseCachePolicy.dependsOnCurrentDate(ConnectorQueryOperation.firstDueReminder))
        #expect(ResponseCachePolicy.dependsOnCurrentDate(ConnectorQueryOperation.newest(limit: 3)))
        #expect(!ResponseCachePolicy.dependsOnCurrentDate(ConnectorQueryOperation.count))
        #expect(!ResponseCachePolicy.dependsOnCurrentDate(ConnectorQueryOperation.oldest(limit: 3)))
    }

    @Test
    func noConnectorPlanUsesTheCache() {
        for operation in [ConnectorQueryOperation.nextEvent, .firstDueReminder, .newest(limit: 1), .count, .oldest(limit: 1)] {
            #expect(!ResponseCachePolicy.mayUseCache(
                question: "Show it",
                attachedContext: "",
                plan: .connector(operation, scope: [.calendar]),
                isFollowUp: false
            ))
        }
    }

    @Test
    func onlyAPlainSelfContainedUndatedQuestionUsesTheCache() {
        let plan = LocalQueryPlan.evidenceSearch(scope: nil)
        #expect(ResponseCachePolicy.mayUseCache(question: "Summarize the plan", attachedContext: "", plan: plan, isFollowUp: false))
        #expect(!ResponseCachePolicy.mayUseCache(question: "Summarize the plan", attachedContext: "Clipboard", plan: plan, isFollowUp: false))
        #expect(!ResponseCachePolicy.mayUseCache(question: "Summarize the plan", attachedContext: "", plan: plan, isFollowUp: true))
        #expect(!ResponseCachePolicy.mayUseCache(question: "Summarize today's plan", attachedContext: "", plan: plan, isFollowUp: false))
        #expect(!ResponseCachePolicy.mayUseCache(question: "What's there in my notes.md?", attachedContext: "", plan: plan, isFollowUp: false))
    }

    // MARK: Answers that are never kept

    @Test(arguments: [
        "",
        "   \n",
        "I couldn't complete that local response because Ollama or the selected model is unavailable. Check Ollama in Settings, then try again.",
        "The local model didn't respond in time.",
        "I couldn't find matching material in the selected connected sources.",
        "I couldn't find the answer to that in Apple Notes.\n\n### Closest matches\n- [S1] Plumber quote",
        "I don't have matching local source material yet. Add a selected Note folder.",
        "Here is the matching local evidence:\n\n- [S1] Plumber quote: 480 dollars\n\n### Sources\n- [S1]",
        "I found matching local evidence:\n\n• [S1] Plumber quote",
        "Harbor Plumbing quoted 480 dollars [S1]." + StreamingChatResponder.cutAnswerNote,
    ])
    func unreusableAnswerIsNeverStored(_ answer: String) {
        #expect(!ResponseCachePolicy.mayStore(answer))
    }

    @Test
    func completeAnswerIsStored() {
        #expect(ResponseCachePolicy.mayStore("Harbor Plumbing quoted 480 dollars [S1].\n\n### Sources\n- [S1] Plumber quote"))
        #expect(ResponseCachePolicy.mayStore("A black hole is a region of spacetime."))
    }

    // MARK: Key

    @Test
    func pipelineVersionIsPartOfTheKey() {
        let current = ResponseCacheKey(prompt: "Summarize the plan", conversation: [], model: "qwen3:8b", sourceRevision: "r1")
        let next = ResponseCacheKey(
            prompt: "Summarize the plan",
            conversation: [],
            model: "qwen3:8b",
            sourceRevision: "r1",
            pipelineVersion: ResponseCacheKey.pipelineVersion + 1
        )
        #expect(current != next)
        #expect(current == ResponseCacheKey(prompt: " summarize  the PLAN ", conversation: [], model: "qwen3:8b", sourceRevision: "r1"))
    }

    @Test
    func keyWrittenBeforeThePipelineVersionNeverMatches() {
        // The key material as builds before the pipeline version hashed it.
        let unversioned = ["qwen3:8b", "r1", "", "summarize the plan"].joined(separator: "\n---\n")
        let oldValue = SHA256.hash(data: Data(unversioned.utf8)).map { String(format: "%02x", $0) }.joined()
        let key = ResponseCacheKey(prompt: "Summarize the plan", conversation: [], model: "qwen3:8b", sourceRevision: "r1")
        #expect(ResponseCacheKey.pipelineVersion >= 2)
        #expect(key.value != oldValue)
    }

    @Test
    func citedChunkIDsAreKeyMaterial() {
        func key(_ chunkIDs: [UUID]) -> ResponseCacheKey {
            ResponseCacheKey(
                prompt: "When?",
                conversation: [ChatMessage(role: .assistant, text: "Friday [S1]", groundingSourceIDs: ["S1"], groundingChunkIDs: chunkIDs)],
                model: "qwen3:8b",
                sourceRevision: "r1"
            )
        }
        let chunk = UUID()
        #expect(key([chunk]) == key([chunk]))
        #expect(key([chunk]) != key([UUID()]))
    }

    // MARK: Responder

    @Test
    func dateDependentQuestionNeverReadsOrWritesTheCache() async throws {
        let upstream = ScriptedResponder(answers: ["You have a dentist visit.", "You have a dentist visit."])
        let cache = CountingResponseCache()
        let responder = Self.cached(upstream, cache: cache)

        for _ in 0..<2 {
            _ = try await Self.collect(responder.stream(ChatRequest(question: "What do I have tomorrow?")))
        }

        #expect(await upstream.callCount == 2)
        #expect(await cache.reads == 0)
        #expect(await cache.writes == 0)
    }

    @Test
    func followUpNeverReadsOrWritesTheCacheButAStandaloneQuestionInTheSameConversationDoes() async throws {
        let upstream = ScriptedResponder(answers: Array(repeating: "Answer [S1].", count: 4))
        let cache = CountingResponseCache()
        let responder = Self.cached(upstream, cache: cache)
        let conversation = [
            ChatMessage(role: .user, text: "What did Harbor Plumbing quote?"),
            ChatMessage(role: .assistant, text: "480 dollars [S1].", groundingSourceIDs: ["S1"], groundingChunkIDs: [UUID()]),
        ]

        for _ in 0..<2 {
            _ = try await Self.collect(responder.stream(ChatRequest(question: "When?", conversation: conversation)))
        }
        #expect(await upstream.callCount == 2, "A follow-up is answered afresh each time.")
        #expect(await cache.reads == 0)
        #expect(await cache.writes == 0)

        for _ in 0..<2 {
            _ = try await Self.collect(responder.stream(ChatRequest(
                question: "Explain how black holes form",
                conversation: conversation
            )))
        }
        #expect(await upstream.callCount == 3, "A question that stands on its own is replayed.")
        #expect(await cache.reads == 2)
        #expect(await cache.writes == 1)
    }

    @Test
    func answerThatEndsInAnErrorIsNeverStored() async throws {
        let upstream = ScriptedResponder(answers: ["Partial answer", "Full answer"], failingCalls: [0])
        let cache = CountingResponseCache()
        let responder = Self.cached(upstream, cache: cache)

        await #expect(throws: (any Error).self) {
            _ = try await Self.collect(responder.stream(ChatRequest(question: "Summarize the plan")))
        }
        #expect(await cache.writes == 0)

        let second = try await Self.collect(responder.stream(ChatRequest(question: "Summarize the plan")))
        #expect(second == "Full answer")
        #expect(await upstream.callCount == 2)
        #expect(await cache.writes == 1)
    }

    @Test
    func storedAnswerTheRulesRefuseIsNotReplayed() async throws {
        let upstream = ScriptedResponder(answers: ["Fresh answer"])
        let cache = CountingResponseCache()
        let key = ResponseCacheKey(prompt: "Summarize the plan", conversation: [], model: "qwen3:8b", sourceRevision: "sources-v1")
        await cache.store("Here is the matching local evidence:\n\n- [S1] Plan", for: key)
        let responder = Self.cached(upstream, cache: cache)

        let answer = try await Self.collect(responder.stream(ChatRequest(question: "Summarize the plan")))

        #expect(answer == "Fresh answer")
        #expect(await upstream.callCount == 1)
    }

    // MARK: Real pipeline terminals

    @Test
    func citationFallbackFromTheRealPipelineIsNeverStored() async throws {
        let fixture = try await PipelineFixture(answers: [
            .init(text: "He quoted 480 dollars."),
            .init(text: "He quoted 480 dollars."),
        ])
        defer { fixture.remove() }
        let cache = CountingResponseCache()
        let responder = Self.cached(fixture.responder, cache: cache, revisions: fixture.repository)

        let first = try await Self.collect(responder.stream(ChatRequest(question: PipelineFixture.question)))
        let second = try await Self.collect(responder.stream(ChatRequest(question: PipelineFixture.question)))

        #expect(fixture.traces.all.map(\.terminal) == ["citation-fallback", "citation-fallback"])
        #expect(first == second)
        #expect(fixture.provider.chatCallCount == 2)
        #expect(await cache.writes == 0)
    }

    @Test
    func answerCutAtTheLengthLimitFromTheRealPipelineIsNeverStored() async throws {
        let cut = ChatCompletion(doneReason: "length", promptTokens: 600, answerTokens: 1_024)
        let fixture = try await PipelineFixture(answers: [
            .init(text: "Harbor Plumbing quoted 480 dollars for the kitchen sink [S1], and", completion: cut),
            .init(text: "Harbor Plumbing quoted 480 dollars for the kitchen sink [S1].", completion: .unknown),
        ])
        defer { fixture.remove() }
        let cache = CountingResponseCache()
        let responder = Self.cached(fixture.responder, cache: cache, revisions: fixture.repository)

        let first = try await Self.collect(responder.stream(ChatRequest(question: PipelineFixture.question)))
        #expect(fixture.traces.all.map(\.terminal) == ["ready"])
        #expect(first.contains(StreamingChatResponder.cutAnswerNote))
        #expect(await cache.writes == 0)

        let second = try await Self.collect(responder.stream(ChatRequest(question: PipelineFixture.question)))
        let third = try await Self.collect(responder.stream(ChatRequest(question: PipelineFixture.question)))
        #expect(!second.contains(StreamingChatResponder.cutAnswerNote))
        #expect(third == second, "A complete answer is replayed.")
        #expect(fixture.provider.chatCallCount == 2)
        #expect(await cache.writes == 1)
    }

    // MARK: Migration

    @Test
    func migrationClearsEveryCachedAnswer() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-cache-migration-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("macbrain.sqlite")
        let conversation = StoredConversation(id: UUID(), title: "Earlier", greeting: "Hello")
        do {
            let database = try NotchBrainDatabase(url: url)
            try await database.migrate(upTo: 28)
        }
        try RawSQLite.execute(
            """
            INSERT INTO response_cache(cache_key, response, model, source_revision, created_at, accessed_at)
                VALUES ('old-key-1', 'Old answer', 'qwen3:8b', 'r1', 0, 0), ('old-key-2', 'Older answer', 'qwen3:8b', 'r1', 0, 0);
            INSERT INTO conversations(id, title, greeting, created_at, updated_at)
                VALUES ('\(conversation.id.uuidString)', 'Earlier', 'Hello', 0, 0);
            """,
            at: url
        )
        #expect(try RawSQLite.integer("PRAGMA user_version", at: url) == 28)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM response_cache", at: url) == 2)

        let upgraded = try NotchBrainDatabase(url: url)
        try await upgraded.migrate()

        #expect(await upgraded.schemaVersion == 29)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM response_cache", at: url) == 0)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM conversations", at: url) == 1, "Only the cache is cleared.")
        #expect(try await upgraded.cachedResponse(for: "old-key-1") == nil)

        try await upgraded.saveCachedResponse("New answer", key: "new-key", model: "qwen3:8b", sourceRevision: "r1")
        #expect(try await upgraded.cachedResponse(for: "new-key") == "New answer")
    }

    // MARK: Helpers

    private static func cached(
        _ upstream: any ChatResponder,
        cache: any ResponseCaching,
        revisions: any SourceRevisionProviding = FixedRevision()
    ) -> ResponseCachingResponder {
        ResponseCachingResponder(
            upstream: upstream,
            cache: cache,
            sourceRevisionProvider: revisions,
            selectedModel: { "qwen3:8b" }
        )
    }

    private static func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> String {
        var text = ""
        for try await token in stream { text.append(token) }
        return text
    }
}

private struct FixedRevision: SourceRevisionProviding {
    func currentSourceRevision() async -> String { "sources-v1" }
}

private actor CountingResponseCache: ResponseCaching {
    private var responses = [ResponseCacheKey: String]()
    private(set) var reads = 0
    private(set) var writes = 0

    func response(for key: ResponseCacheKey) -> String? {
        reads += 1
        return responses[key]
    }

    func store(_ response: String, for key: ResponseCacheKey) {
        writes += 1
        responses[key] = response
    }
}

private struct ScriptedFailure: Error {}

/// Answers with the next scripted text; calls listed in `failingCalls`
/// yield their text and then fail.
private actor ScriptedResponder: ChatResponder {
    private var answers: [String]
    private let failingCalls: Set<Int>
    private(set) var callCount = 0

    init(answers: [String], failingCalls: Set<Int> = []) {
        self.answers = answers
        self.failingCalls = failingCalls
    }

    func respond(to prompt: String) async throws -> String { "" }

    nonisolated func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                let (answer, fails) = await self.next()
                continuation.yield(answer)
                if fails {
                    continuation.finish(throwing: ScriptedFailure())
                } else {
                    continuation.finish()
                }
            }
        }
    }

    private func next() -> (String, Bool) {
        let call = callCount
        callCount += 1
        return (answers.isEmpty ? "" : answers.removeFirst(), failingCalls.contains(call))
    }
}

/// The real `StreamingChatResponder` over a synthetic notes source, with a
/// model that answers from a script.
private struct PipelineFixture {
    static let question = "What did Harbor Plumbing quote for the kitchen sink?"

    struct Answer: Sendable {
        let text: String
        var completion: ChatCompletion = .unknown
    }

    let directory: URL
    let repository: LocalSourceRepository
    let provider: ScriptedModelProvider
    let responder: StreamingChatResponder
    let traces = TraceBox()

    init(answers: [Answer]) async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-cache-pipeline-" + UUID().uuidString, isDirectory: true)
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let notes = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Home",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(record: notes, documents: [
            ("Plumber quote", "Dev from Harbor Plumbing quoted 480 dollars to repair the kitchen sink."),
            ("Plumber visit", "Harbor Plumbing is booked for Thursday at nine in the morning."),
        ].map { title, text in
            ConnectorDocument(
                connectorID: notes.id,
                externalID: title.lowercased().replacingOccurrences(of: " ", with: "-"),
                title: title,
                text: text,
                sourceLabel: notes.displayName
            )
        })
        provider = ScriptedModelProvider(answers: answers)
        let traces = traces
        responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            retrievalTrace: { traces.record($0) }
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class TraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var traces = [RetrievalTrace]()

    var all: [RetrievalTrace] { lock.withLock { traces } }

    func record(_ trace: RetrievalTrace) {
        lock.withLock { traces.append(trace) }
    }
}

private final class ScriptedModelProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [PipelineFixture.Answer]
    private var calls = 0

    init(answers: [PipelineFixture.Answer]) {
        self.answers = answers
    }

    var chatCallCount: Int { lock.withLock { calls } }

    func status() async -> InferenceProviderStatus {
        .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let answer = lock.withLock { () -> PipelineFixture.Answer in
            calls += 1
            return answers.isEmpty ? .init(text: "") : answers.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.token(answer.text))
            continuation.yield(.finished(answer.completion))
            continuation.finish()
        }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in InferenceEmbedding(values: [1, 0]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
