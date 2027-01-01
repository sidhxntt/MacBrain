import CryptoKit
import Foundation
import Testing
@testable import MacBrain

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
        "Emails from the last 7 days",
        "What changed in the past 2 weeks?",
        "Anything within the next 3 days?",
        "What happens in two weeks?",
        "What did I note since the launch?",
        "Which tasks are open until the release?",
        "What have I been reading lately?",
        "Trips in March",
        "What are the next steps in the launch plan?",
        "List the last items in the packing list",
        "Plans for the coming few days",
    ])
    func dateDependentQuestionIsRecognised(_ question: String) {
        #expect(ResponseCachePolicy.dependsOnCurrentDate(question))
    }

    @Test(arguments: [
        "What did we decide about the roadmap?",
        "Summarize the plan",
        "Who knows the wifi password policy?",
        "What is Kubernetes?",
        "What did Harbor Plumbing quote for the kitchen sink?",
        "Explain black holes",
        "May I see the roadmap?",
        "What did the team decide in the meeting?",
        "How many notes do I have in three folders?",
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
        StreamingChatResponder.providerUnavailableMessage,
        StreamingChatResponder.scopedNoEvidenceMessage,
        NotFoundSentinel.reply(evidence: [], scope: [.appleNotes]),
        LocalKnowledgeResponder.noSourcesMessage,
        StreamingChatResponder.evidenceFallbackOpening + "\n\n- [S1] Plumber quote: 480 dollars\n\n### Sources\n- [S1]",
        AnswerFallback.legacyExcerptOpenings[1] + "\n\n• [S1] Plumber quote",
        "Harbor Plumbing quoted 480 dollars [S1]." + StreamingChatResponder.cutAnswerNote,
    ])
    func unreusableAnswerIsNeverStored(_ answer: String) {
        #expect(!ResponseCachePolicy.mayStore(answer))
    }

    @Test(arguments: [
        "I couldn't complete that local response because Ollama or the selected model is unavailable. Check Ollama in Settings, then try again.",
        "I couldn't find matching material in the selected connected sources.",
        "I couldn't find the answer to that in Apple Notes.\n\n### Closest matches\n- [S1] Plumber quote",
        "I found related items, but couldn't confirm an answer from them.\n\n### Closest matches\n- [S1] Plumber quote",
    ])
    func unreusableAnswerAsTheUserSeesItIsNeverStored(_ answer: String) {
        #expect(!ResponseCachePolicy.mayStore(answer))
    }

    /// Every no-evidence reply of the relevance gate, the indexing variants
    /// included, is a constant the policy refuses (Task 8 fix round 5).
    @Test(arguments: [
        StreamingChatResponder.scopedNoEvidenceMessage,
        StreamingChatResponder.scopedNoEvidenceWhileIndexingMessage,
        StreamingChatResponder.personalQuestionWhileIndexingMessage,
        StreamingChatResponder.noEvidenceMessage(semanticIncomplete: false),
        StreamingChatResponder.noEvidenceMessage(semanticIncomplete: true),
    ])
    func everyNoEvidenceReplyIsNeverStored(_ answer: String) {
        #expect(!ResponseCachePolicy.mayStore(answer))
        #expect(!ResponseCachePolicy.mayStore("  " + answer + "\n"))
    }

    @Test
    func completeAnswerIsStored() {
        #expect(ResponseCachePolicy.mayStore("Harbor Plumbing quoted 480 dollars [S1].\n\n### Sources\n- [S1] Plumber quote"))
        #expect(ResponseCachePolicy.mayStore("A black hole is a region of spacetime."))
    }

    // MARK: Key

    private static let berlin = TimeZone(identifier: "Europe/Berlin")!
    /// 2026-12-22 10:00 in Berlin.
    private static let morning = Date(timeIntervalSince1970: 1_797_930_000)

    private static func key(
        _ prompt: String = "Summarize the plan",
        conversation: [ChatMessage] = [],
        embeddingIndex: String = "nomic-embed-text",
        at date: Date = morning,
        in timeZone: TimeZone = berlin,
        pipelineVersion: Int = ResponseCacheKey.pipelineVersion
    ) -> ResponseCacheKey {
        ResponseCacheKey(
            prompt: prompt,
            conversation: conversation,
            model: "qwen3:8b",
            embeddingIndex: embeddingIndex,
            sourceRevision: "r1",
            currentDate: date,
            timeZone: timeZone,
            pipelineVersion: pipelineVersion
        )
    }

    @Test
    func pipelineVersionIsPartOfTheKey() {
        #expect(Self.key() != Self.key(pipelineVersion: ResponseCacheKey.pipelineVersion + 1))
        #expect(Self.key() == Self.key(" summarize  the PLAN "))
    }

    @Test
    func keyWrittenBeforeThePipelineVersionNeverMatches() {
        // The key material as builds before the pipeline version hashed it.
        let unversioned = ["qwen3:8b", "r1", "", "summarize the plan"].joined(separator: "\n---\n")
        let oldValue = SHA256.hash(data: Data(unversioned.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(ResponseCacheKey.pipelineVersion >= 2)
        #expect(Self.key().value != oldValue)
    }

    @Test
    func keyHoldsTheLocalDayAndTimeZone() {
        let evening = Self.morning.addingTimeInterval(12 * 3_600) // 22:00 the same day
        let nextMorning = Self.morning.addingTimeInterval(24 * 3_600)
        #expect(Self.key() == Self.key(at: evening), "The same local day shares answers.")
        #expect(Self.key() != Self.key(at: nextMorning), "The next local day does not.")
        // 10:00 in Berlin is the same instant as 09:00 in London: same
        // date, another zone.
        #expect(Self.key() != Self.key(in: TimeZone(identifier: "Europe/London")!))
        // 23:30 in Berlin is already the next day in Tokyo.
        let lateEvening = Self.morning.addingTimeInterval(13.5 * 3_600)
        #expect(Self.key(at: lateEvening) != Self.key(at: lateEvening, in: TimeZone(identifier: "Asia/Tokyo")!))
    }

    @Test
    func embeddingIndexIsPartOfTheKey() {
        #expect(Self.key() != Self.key(embeddingIndex: EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")))
        #expect(
            Self.key(embeddingIndex: EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text"))
                != Self.key(embeddingIndex: EmbeddingIndex.currentIdentifier(embeddingModel: "mxbai-embed-large"))
        )
    }

    @Test
    func citedChunkIDsAreKeyMaterial() {
        func key(_ chunkIDs: [UUID]) -> ResponseCacheKey {
            Self.key("When?", conversation: [
                ChatMessage(role: .assistant, text: "Friday [S1]", groundingSourceIDs: ["S1"], groundingChunkIDs: chunkIDs)
            ])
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
        let clock = TestClock(Self.morning)
        let key = ResponseCacheKey(
            prompt: "Summarize the plan",
            conversation: [],
            model: "qwen3:8b",
            embeddingIndex: EmbeddingIndex.currentIdentifier(embeddingModel: Self.embeddingModel),
            sourceRevision: "sources-v1",
            currentDate: Self.morning,
            timeZone: Self.berlin
        )
        await cache.store(CachedResponse(text: StreamingChatResponder.evidenceFallbackOpening + "\n\n- [S1] Plan"), for: key)
        let responder = Self.cached(upstream, cache: cache, clock: clock)

        let answer = try await Self.collect(responder.stream(ChatRequest(question: "Summarize the plan")))

        #expect(answer == "Fresh answer")
        #expect(await upstream.callCount == 1)
        #expect(await cache.writes == 2, "The seeded row, then the fresh answer.")
    }

    @Test
    func sameQuestionOnTheNextLocalDayIsAnsweredAfresh() async throws {
        let upstream = ScriptedResponder(answers: ["Tomorrow (Wednesday).", "Today.", "Today."])
        let cache = CountingResponseCache()
        let clock = TestClock(Self.morning)
        let responder = Self.cached(upstream, cache: cache, clock: clock)
        let question = "When is the dentist appointment?"
        #expect(!ResponseCachePolicy.dependsOnCurrentDate(question))

        let first = try await Self.collect(responder.stream(ChatRequest(question: question)))
        clock.advance(by: 6 * 3_600)
        let laterThatDay = try await Self.collect(responder.stream(ChatRequest(question: question)))
        clock.advance(by: 12 * 3_600)
        let nextDay = try await Self.collect(responder.stream(ChatRequest(question: question)))

        #expect(first == "Tomorrow (Wednesday).")
        #expect(laterThatDay == first, "Replayed the same local day.")
        #expect(nextDay == "Today.", "Answered afresh the next local day.")
        #expect(await upstream.callCount == 2)
    }

    @Test
    func replayedAnswerHandsBackTheChunksItCites() async throws {
        let answer = PipelineFixture.Answer(text: "Harbor Plumbing quoted 480 dollars for the kitchen sink [S1].")
        let fixture = try await PipelineFixture(answers: [answer, answer])
        defer { fixture.remove() }
        let responder = Self.cached(fixture.responder, cache: CountingResponseCache(), revisions: fixture.repository)

        // Asked first without a recorder: the cache still keeps the chunks.
        let first = try await Self.collect(responder.stream(ChatRequest(question: PipelineFixture.question)))
        let replayGrounding = AnswerGroundingRecorder()
        let replayed = try await Self.collect(responder.stream(ChatRequest(
            question: PipelineFixture.question,
            grounding: replayGrounding
        )))
        let freshGrounding = AnswerGroundingRecorder()
        _ = try await Self.collect(fixture.responder.stream(ChatRequest(
            question: PipelineFixture.question,
            grounding: freshGrounding
        )))

        #expect(replayed == first)
        #expect(fixture.provider.chatCallCount == 2, "The replay made no model call; the direct ask did.")
        #expect(!replayGrounding.chunkIDs.isEmpty)
        #expect(replayGrounding.chunkIDs == freshGrounding.chunkIDs)
    }

    // MARK: Real pipeline terminals

    @Test
    func citationFallbackFromTheRealPipelineIsNeverStored() async throws {
        let fixture = try await PipelineFixture(answers: [
            // Each ask and its one corrective request.
            .init(text: "He quoted 480 dollars."),
            .init(text: "He quoted 480 dollars."),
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
        #expect(fixture.provider.chatCallCount == 4)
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

    @Test
    func scopedQuestionWithNoEvidenceFromTheRealPipelineIsNeverStored() async throws {
        let fixture = try await PipelineFixture(answers: [])
        defer { fixture.remove() }
        let cache = CountingResponseCache()
        let responder = Self.cached(fixture.responder, cache: cache, revisions: fixture.repository)
        let question = "What did the roofer say about the gutters in Apple Notes?"

        let first = try await Self.collect(responder.stream(ChatRequest(question: question)))
        _ = try await Self.collect(responder.stream(ChatRequest(question: question)))

        #expect(fixture.traces.all.map(\.terminal) == ["local-no-evidence", "local-no-evidence"])
        // The fixture's notes have no vectors yet (their first backfill), so
        // the reply says meaning-based search is still being prepared.
        #expect(first == StreamingChatResponder.noEvidenceMessage(scope: [.appleNotes], semanticIncomplete: true))
        #expect(await cache.writes == 0)
    }

    @Test
    func providerUnavailableAndLexicalFallbackFromTheRealPipelineAreNeverStored() async throws {
        let fixture = try await PipelineFixture(answers: [], providerIsReady: false)
        defer { fixture.remove() }
        let cache = CountingResponseCache()
        let responder = Self.cached(fixture.responder, cache: cache, revisions: fixture.repository)

        for question in ["Explain how black holes form", PipelineFixture.question] {
            _ = try await Self.collect(responder.stream(ChatRequest(question: question)))
            _ = try await Self.collect(responder.stream(ChatRequest(question: question)))
        }

        #expect(fixture.traces.all.map(\.terminal) == [
            "provider-unavailable", "provider-unavailable", "lexical-fallback", "lexical-fallback",
        ])
        #expect(await cache.writes == 0)
    }

    // MARK: Migration

    @Test
    func migrationClearsEveryCachedAnswer() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-cache-migration-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("macbrain.sqlite")
        let conversation = StoredConversation(id: UUID(), title: "Earlier", greeting: "Hello")
        do {
            let database = try MacBrainDatabase(url: url)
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
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM pragma_table_info('response_cache') WHERE name = 'cited_chunk_ids'", at: url) == 0)

        let upgraded = try MacBrainDatabase(url: url)
        try await upgraded.migrate()

        #expect(await upgraded.schemaVersion == 30)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM response_cache", at: url) == 0)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM pragma_table_info('response_cache') WHERE name = 'cited_chunk_ids'", at: url) == 1)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM conversations", at: url) == 1, "Only the cache is cleared.")
        #expect(try await upgraded.cachedResponse(for: "old-key-1") == nil)

        let chunkIDs = [UUID()]
        try await upgraded.saveCachedResponse(
            CachedResponse(text: "New answer", citedChunkIDs: chunkIDs),
            key: "new-key",
            model: "qwen3:8b",
            sourceRevision: "r1"
        )
        #expect(try await upgraded.cachedResponse(for: "new-key") == CachedResponse(text: "New answer", citedChunkIDs: chunkIDs))
    }

    // MARK: Helpers

    private static let embeddingModel = "nomic-embed-text"

    private static func cached(
        _ upstream: any ChatResponder,
        cache: any ResponseCaching,
        revisions: any SourceRevisionProviding = FixedRevision(),
        clock: TestClock = TestClock(morning)
    ) -> ResponseCachingResponder {
        ResponseCachingResponder(
            upstream: upstream,
            cache: cache,
            sourceRevisionProvider: revisions,
            selectedModel: { "qwen3:8b" },
            selectedEmbeddingModel: { embeddingModel },
            now: { clock.now },
            timeZone: { berlin }
        )
    }

    private static func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> String {
        var text = ""
        for try await token in stream { text.append(token) }
        return text
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date { lock.withLock { current } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

private struct FixedRevision: SourceRevisionProviding {
    func currentSourceRevision() async -> String { "sources-v1" }
}

private actor CountingResponseCache: ResponseCaching {
    private var responses = [ResponseCacheKey: CachedResponse]()
    private(set) var reads = 0
    private(set) var writes = 0

    func response(for key: ResponseCacheKey) -> CachedResponse? {
        reads += 1
        return responses[key]
    }

    func store(_ response: CachedResponse, for key: ResponseCacheKey) {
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

    init(answers: [Answer], providerIsReady: Bool = true) async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-cache-pipeline-" + UUID().uuidString, isDirectory: true)
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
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
        provider = ScriptedModelProvider(answers: answers, isReady: providerIsReady)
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
    private let isReady: Bool

    init(answers: [PipelineFixture.Answer], isReady: Bool) {
        self.answers = answers
        self.isReady = isReady
    }

    var chatCallCount: Int { lock.withLock { calls } }

    func status() async -> InferenceProviderStatus {
        isReady
            ? .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
            : .unavailable("Ollama is not running.")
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
