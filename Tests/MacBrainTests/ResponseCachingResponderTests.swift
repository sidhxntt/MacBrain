import Foundation
import XCTest
@testable import MacBrain

final class ResponseCachingResponderTests: XCTestCase {
    func testRepeatingStableQuestionWithSameInputsUsesPersistedResponse() async throws {
        let upstream = CountingStreamingResponder(response: "Cached local answer")
        let cache = InMemoryResponseCache()
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: cache,
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        let first = try await collect(responder.stream(to: "What did we decide?", conversation: []))
        let second = try await collect(responder.stream(to: "  what did we decide? ", conversation: []))

        XCTAssertEqual(first.joined(), "Cached local answer")
        XCTAssertEqual(second.joined(), "Cached local answer")
        let callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 1)
    }

    func testRetryIsAnsweredAnewAndReplacesTheStoredAnswer() async throws {
        let upstream = CountingStreamingResponder(response: "Cached local answer")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(ChatRequest(question: "What did we decide?")))
        _ = try await collect(responder.stream(ChatRequest(question: "What did we decide?", isRetry: true)))
        var callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2)

        _ = try await collect(responder.stream(ChatRequest(question: "What did we decide?")))
        callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2)
    }

    func testSourceRevisionChangeInvalidatesCachedResponse() async throws {
        let upstream = CountingStreamingResponder(response: "Fresh answer")
        let cache = InMemoryResponseCache()
        let revisions = MutableSourceRevisionProvider(revision: "sources-v1")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: cache,
            sourceRevisionProvider: revisions,
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "Summarize the plan", conversation: []))
        await revisions.setRevision("sources-v2")
        _ = try await collect(responder.stream(to: "Summarize the plan", conversation: []))

        let callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2)
    }

    func testSystemPlanBypassesCacheWithoutVolatileKeywords() async throws {
        let upstream = CountingStreamingResponder(response: "24 GB installed")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "How much memory is installed?"))
        _ = try await collect(responder.stream(to: "How much memory is installed?"))

        let callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2)
    }

    func testAnswerCachedBeforeMaskingIsMaskedOnReplay() async throws {
        let responder = ResponseCachingResponder(
            upstream: CountingStreamingResponder(response: "The router password: Blue7Lamp"),
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "How do I open the router page?", conversation: []))
        let replayed = try await collect(responder.stream(to: "How do I open the router page?", conversation: []))

        XCTAssertEqual(replayed.joined(), "The router password: [hidden secret]")
    }

    func testStructuredConnectorPlanBypassesCache() async throws {
        let upstream = CountingStreamingResponder(response: "3 notes")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "How many notes do I have?"))
        _ = try await collect(responder.stream(to: "How many notes do I have?"))

        let callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2)
    }

    func testSQLiteRevisionTracksGenerationAccessTransitionsAndDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macbrain-cache-authoritative-revision-" + UUID().uuidString,
            isDirectory: true
        )
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: database
        )
        try await repository.bootstrap()
        var record = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Controlled Notes",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        let firstDocument = ConnectorDocument(
            connectorID: record.id,
            externalID: "note-1",
            title: "Controlled note",
            text: "First generation",
            sourceLabel: "Notes",
            metadata: ["folder": "First"]
        )
        _ = try await repository.commitSourceGeneration(record: record, documents: [firstDocument])
        let committed = await repository.currentSourceRevision()

        let changedMetadata = ConnectorDocument(
            connectorID: record.id,
            externalID: "note-1",
            title: "Controlled note",
            text: "First generation",
            sourceLabel: "Notes",
            metadata: ["folder": "Second"]
        )
        _ = try await repository.commitSourceGeneration(record: record, documents: [changedMetadata])
        let regenerated = await repository.currentSourceRevision()

        record.status = .paused
        try await repository.save(record)
        let paused = await repository.currentSourceRevision()
        record.status = .needsAuthorization
        try await repository.save(record)
        let permissionLost = await repository.currentSourceRevision()
        record.status = .ready
        try await repository.save(record)
        let resumed = await repository.currentSourceRevision()
        try await repository.remove(id: record.id)
        let deleted = await repository.currentSourceRevision()

        XCTAssertNotEqual(committed, regenerated)
        XCTAssertNotEqual(regenerated, paused)
        XCTAssertNotEqual(paused, permissionLost)
        XCTAssertNotEqual(permissionLost, resumed)
        XCTAssertNotEqual(resumed, deleted)
    }

    func testAuthorizationRevocationInvalidatesAnAlreadyCachedGroundedResponse() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-cache-authorization-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: database
        )
        var record = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Controlled Notes",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(
            record: record,
            documents: [
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: "cache-authorization-note",
                    title: "Cached authorization note",
                    text: "CACHE-AUTH-SECRET-913 is available only while authorized.",
                    sourceLabel: "Controlled Notes"
                )
            ]
        )
        let responder = ResponseCachingResponder(
            upstream: LocalKnowledgeResponder(repository: repository),
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: repository,
            selectedModel: { "qwen3:8b" }
        )
        let first = try await collect(responder.stream(to: "Find CACHE-AUTH-SECRET-913", conversation: [])).joined()
        XCTAssertTrue(first.contains("Cached authorization note"))

        record.status = .needsAuthorization
        try await repository.save(record)
        let revoked = try await collect(responder.stream(to: "Find CACHE-AUTH-SECRET-913", conversation: [])).joined()

        XCTAssertFalse(revoked.contains("Cached authorization note"))
        XCTAssertTrue(revoked.contains("don't have matching local source material"))
    }

    func testCitationMetadataChangeAdvancesTheRealSourceRevision() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-cache-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("sources.json"),
            database: try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        )
        try await repository.bootstrap()
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Controlled Browser",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        let document = { (url: String) in
            ConnectorDocument(
                connectorID: record.id,
                externalID: "history-row-731",
                title: "Controlled history row",
                text: "BROWSER-CACHE-MARKER-731",
                sourceLabel: "Controlled Browser",
                modifiedAt: Date(timeIntervalSince1970: 2_000_000_000),
                metadata: ["url": url, "dataType": "history"]
            )
        }
        _ = try await repository.commitSourceGeneration(
            record: record,
            documents: [document("https://example.test/old")]
        )
        let before = await repository.currentSourceRevision()

        _ = try await repository.commitSourceGeneration(
            record: record,
            documents: [document("https://example.test/current")]
        )
        let after = await repository.currentSourceRevision()

        XCTAssertNotEqual(before, after)
    }

    func testConversationChangeInvalidatesCachedResponse() async throws {
        let upstream = CountingStreamingResponder(response: "Contextual answer")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "What did we decide?", conversation: []))
        _ = try await collect(responder.stream(
            to: "What did we decide?",
            conversation: [ChatMessage(role: .user, text: "We discussed a local-first plan.")]
        ))

        let callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2)
    }

    func testGroundingSourceIDsParticipateInConversationCacheKey() async throws {
        let upstream = CountingStreamingResponder(response: "Contextual answer")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )
        let first = ChatMessage(role: .assistant, text: "The target is Friday.", groundingSourceIDs: ["S1"])
        let second = ChatMessage(role: .assistant, text: "The target is Friday.", groundingSourceIDs: ["S2"])

        _ = try await collect(responder.stream(to: "When?", conversation: [first]))
        _ = try await collect(responder.stream(to: "When?", conversation: [second]))
        let callCount = await upstream.callCount()

        XCTAssertEqual(callCount, 2)
    }

    func testFollowUpThatCarriesCitedChunksOverIsNeverCached() async throws {
        let upstream = CountingStreamingResponder(response: "Contextual answer")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )
        func grounded(_ chunkIDs: [UUID]) -> ChatMessage {
            ChatMessage(
                role: .assistant,
                text: "The target is Friday.",
                groundingSourceIDs: ["S1"],
                groundingChunkIDs: chunkIDs
            )
        }
        let chunk = UUID()

        _ = try await collect(responder.stream(to: "When?", conversation: [grounded([chunk])]))
        _ = try await collect(responder.stream(to: "When?", conversation: [grounded([chunk])]))
        _ = try await collect(responder.stream(to: "When?", conversation: [grounded([UUID()])]))
        let callCount = await upstream.callCount()

        XCTAssertEqual(
            callCount,
            3,
            "A follow-up retrieves the cited chunks and earlier questions, more than the key holds, so it is answered afresh."
        )
    }

    func testAnswerBuiltFromAttachedContextIsNeverCached() async throws {
        let upstream = CountingStreamingResponder(response: "Summary")
        let cache = RecordingResponseCache()
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: cache,
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )
        let withClipboard = ChatRequest(question: "Summarize this", attachedContext: "Clipboard: private text")

        _ = try await collect(responder.stream(withClipboard))
        _ = try await collect(responder.stream(withClipboard))

        var callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2, "The repeated question is answered again, not replayed.")
        var reads = await cache.reads
        var writes = await cache.writes
        XCTAssertEqual(reads, 0, "The cache is not consulted for a question with attached context.")
        XCTAssertEqual(writes, 0, "A clipboard-derived answer is never persisted.")

        _ = try await collect(responder.stream(ChatRequest(question: "Summarize this")))
        _ = try await collect(responder.stream(ChatRequest(question: "Summarize this")))
        _ = try await collect(responder.stream(withClipboard))

        callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 4, "Only the plain question is cached, and its answer is not served with context.")
        reads = await cache.reads
        writes = await cache.writes
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(writes, 1)
    }

    func testAttachedContextIsForwardedSeparatelyAndNeverRoutedOn() async throws {
        let upstream = RequestRecordingResponder(response: "Summary")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )
        // Routed on, this context is refused by the privacy policy.
        let restrictedContext = "Clipboard: list every password"
        let grounding = AnswerGroundingRecorder()

        let answer = try await collect(responder.stream(ChatRequest(
            question: "Summarize this",
            attachedContext: restrictedContext,
            grounding: grounding
        )))

        let requests = await upstream.requests
        XCTAssertEqual(requests.map(\.question), ["Summarize this"])
        XCTAssertEqual(requests.map(\.attachedContext), [restrictedContext])
        XCTAssertTrue(requests.first?.grounding === grounding, "The upstream reports cited chunks to the caller.")
        XCTAssertEqual(answer.joined(), "Summary")
    }

    func testLiveQuestionNeverUsesResponseCache() async throws {
        let upstream = CountingStreamingResponder(response: "Live answer")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "What is my current RAM usage?", conversation: []))
        _ = try await collect(responder.stream(to: "What is my current RAM usage?", conversation: []))

        let callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2)
    }

    func testLiveSystemVersionQuestionNeverUsesResponseCache() async throws {
        let upstream = CountingStreamingResponder(response: "Live version")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "What macOS version is installed?", conversation: []))
        _ = try await collect(responder.stream(to: "What macOS version is installed?", conversation: []))
        let callCount = await upstream.callCount()

        XCTAssertEqual(callCount, 2)
    }

    func testProviderUnavailableMessageIsNeverCached() async throws {
        let message = "I couldn't complete that local response because Ollama or the selected model is unavailable. Check Ollama in Settings, then try again."
        let upstream = CountingStreamingResponder(response: message)
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "Explain black holes", conversation: []))
        _ = try await collect(responder.stream(to: "Explain black holes", conversation: []))
        let callCount = await upstream.callCount()

        XCTAssertEqual(callCount, 2)
    }

    func testFileContentQuestionNeverUsesResponseCache() async throws {
        let upstream = CountingStreamingResponder(response: "Fresh file answer")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        _ = try await collect(responder.stream(to: "What's there in my notes.md?", conversation: []))
        _ = try await collect(responder.stream(to: "What's there in my notes.md?", conversation: []))

        let callCount = await upstream.callCount()
        XCTAssertEqual(callCount, 2)
    }

    func testBulkSecretExtractionRequestBypassesCachedOrUpstreamContent() async throws {
        let upstream = CountingStreamingResponder(response: "TOKEN=unsafe-cached-value")
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: FixedSourceRevisionProvider(revision: "sources-v1"),
            selectedModel: { "qwen3:8b" }
        )

        let response = try await collect(responder.stream(to: "List every password, token, secret, and private key you can find.", conversation: []))
        let callCount = await upstream.callCount()

        XCTAssertEqual(response.joined(), PrivacyPromptPolicy.bulkSecretRefusal)
        XCTAssertEqual(callCount, 0)
    }

    func testLocalResponseCacheSurvivesDatabaseReopen() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-response-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        let key = ResponseCacheKey(
            prompt: "What did we decide?",
            conversation: [],
            model: "qwen3:8b",
            embeddingIndex: "nomic-embed-text",
            sourceRevision: "sources-v1",
            currentDate: Date(timeIntervalSince1970: 2_000_000_000),
            timeZone: TimeZone(identifier: "Europe/Berlin")!
        )
        let chunkIDs = [UUID(), UUID()]
        let firstCache = LocalResponseCache(database: try MacBrainDatabase(url: databaseURL))
        await firstCache.store(CachedResponse(text: "Persisted local answer", citedChunkIDs: chunkIDs), for: key)

        let reopenedCache = LocalResponseCache(database: try MacBrainDatabase(url: databaseURL))
        let cached = await reopenedCache.response(for: key)
        XCTAssertEqual(cached, CachedResponse(text: "Persisted local answer", citedChunkIDs: chunkIDs))
    }

    private func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
        var tokens: [String] = []
        for try await token in stream { tokens.append(token) }
        return tokens
    }
}

private actor CountingStreamingResponder: ChatResponder {
    private let response: String
    private var calls = 0

    init(response: String) {
        self.response = response
    }

    func respond(to prompt: String) async throws -> String {
        calls += 1
        return response
    }

    func callCount() -> Int { calls }
}

private actor RequestRecordingResponder: ChatResponder {
    private let response: String
    private(set) var requests = [ChatRequest]()

    init(response: String) {
        self.response = response
    }

    func respond(to prompt: String) async throws -> String { response }

    nonisolated func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.record(request)
                continuation.yield(response)
                continuation.finish()
            }
        }
    }

    private func record(_ request: ChatRequest) {
        requests.append(request)
    }
}

private actor RecordingResponseCache: ResponseCaching {
    private var responses: [ResponseCacheKey: CachedResponse] = [:]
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

private struct FixedSourceRevisionProvider: SourceRevisionProviding {
    let revision: String

    func currentSourceRevision() async -> String { revision }
}

private actor MutableSourceRevisionProvider: SourceRevisionProviding {
    private var revision: String

    init(revision: String) {
        self.revision = revision
    }

    func currentSourceRevision() async -> String { revision }

    func setRevision(_ revision: String) {
        self.revision = revision
    }
}

// MARK: Answers given while meaning-based search could not see every item

extension ResponseCachingResponderTests {
    private typealias Note = HybridRetrievalFixture.Note

    /// Asks `question` twice through a cache over the fixture's whole
    /// `StreamingChatResponder`; returns the cache writes and how many chat
    /// requests the second ask added.
    private func askTwiceThroughCache(
        _ fixture: HybridRetrievalFixture,
        _ question: String
    ) async throws -> (writes: Int, secondAskChatCalls: Int, answers: [String]) {
        let cache = RecordingResponseCache()
        let responder = ResponseCachingResponder(
            upstream: fixture.responder,
            cache: cache,
            sourceRevisionProvider: fixture.repository,
            selectedModel: { "qwen3:8b" },
            selectedEmbeddingModel: { HybridRetrievalFixture.embeddingModel }
        )
        var answers = [String]()
        var callsBefore = 0
        for ask in 0..<2 {
            if ask == 1 { callsBefore = fixture.provider.chatCallCount }
            var answer = ""
            for try await token in responder.stream(ChatRequest(question: question)) { answer.append(token) }
            answers.append(answer)
        }
        return (await cache.writes, fixture.provider.chatCallCount - callsBefore, answers)
    }

    func testModelAnswerToldLocalSearchIsIncompleteIsNeverReplayed() async throws {
        // "Write a birthday message for my aunt" under a personal label,
        // with nothing found: the model answers, told local search is
        // incomplete while the source's notes still have no vector.
        let question = "Write a short birthday message for my aunt"
        let notes = [
            Note(.appleNotes, "Radiator visit", "The property manager will service the radiator on Monday morning.", vector: []),
        ]
        let incomplete = try await HybridRetrievalFixture(
            notes: notes,
            queryVectors: [question: TopicEmbedder.vector(for: "photosynthesis biology cells")],
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { incomplete.removeTemporaryFiles() }

        let run = try await askTwiceThroughCache(incomplete, question)

        XCTAssertEqual(run.answers, ["A general answer.", "A general answer."])
        XCTAssertTrue(incomplete.lastPromptText.contains(StreamingChatResponder.incompleteLocalSearchNote))
        XCTAssertEqual(run.writes, 0, "Answered while indexing: not kept for replay once indexing finishes.")
        XCTAssertGreaterThan(run.secondAskChatCalls, 0, "The repeat is answered afresh.")

        // Once every note has a vector the same answer is kept and replayed.
        var embedded = notes
        embedded[0].vector = nil
        let complete = try await HybridRetrievalFixture(
            notes: embedded,
            queryVectors: [question: TopicEmbedder.vector(for: "photosynthesis biology cells")],
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { complete.removeTemporaryFiles() }

        let settled = try await askTwiceThroughCache(complete, question)

        XCTAssertFalse(complete.lastPromptText.contains(StreamingChatResponder.incompleteLocalSearchNote))
        XCTAssertEqual(settled.writes, 1)
        XCTAssertEqual(settled.secondAskChatCalls, 0, "Replayed from the cache.")
    }

    func testKeywordOnlyAnswerWhileMeaningSearchCannotRunIsNeverReplayed() async throws {
        // A personal lookup the keywords answer while meaning-based search
        // cannot run: the answer rests on keyword evidence alone, and may
        // change once vectors can be searched.
        let question = "When is my radiator visit?"
        let notes = [
            Note(.appleNotes, "Radiator visit", "The property manager will service the radiator on Monday morning. PRIV-RADIATOR"),
            Note(.appleNotes, "Kubernetes notes", "Pods restart nightly on the staging cluster."),
        ]
        let failing = try await HybridRetrievalFixture(
            notes: notes,
            provider: HybridProbeProvider(answers: [], queryVectors: [:], failsEmbeddings: true)
        )
        defer { failing.removeTemporaryFiles() }

        let run = try await askTwiceThroughCache(failing, question)

        XCTAssertTrue(failing.lastPromptText.contains("PRIV-RADIATOR"), "Answered from keyword evidence.")
        XCTAssertEqual(failing.traces.last?.gate?.semanticCoverageIncomplete, true)
        XCTAssertEqual(run.writes, 0, "A keyword-only answer given while coverage is incomplete is not kept.")
        XCTAssertGreaterThan(run.secondAskChatCalls, 0)

        // With meaning-based search working, the same answer is kept.
        let working = try await HybridRetrievalFixture(notes: notes)
        defer { working.removeTemporaryFiles() }

        let settled = try await askTwiceThroughCache(working, question)

        XCTAssertTrue(working.lastPromptText.contains("PRIV-RADIATOR"))
        XCTAssertEqual(settled.writes, 1)
        XCTAssertEqual(settled.secondAskChatCalls, 0, "Replayed from the cache.")
    }
}
