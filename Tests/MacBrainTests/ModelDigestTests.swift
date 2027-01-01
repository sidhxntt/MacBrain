import Foundation
import os
import Testing
@testable import MacBrain

/// A model name can start to mean other weights. These tests cover what
/// MacBrain does with the digest that tells the two apart: nothing when it is
/// first recorded, and a notice, new vectors and no replayed answers when it
/// changes.
struct ModelDigestTests {
    private static let model = "test-embed"

    // MARK: Lookup

    @Test func aDigestIsFoundUnderEveryNameOfTheSameModel() {
        let digests = ModelDigests([
            .init(name: "nomic-embed-text:latest", size: nil, parameterSize: nil, quantization: nil, digest: "aaa"),
            .init(name: "qwen3:8b", size: nil, parameterSize: nil, quantization: nil),
        ])

        #expect(digests["nomic-embed-text"] == "aaa")
        #expect(digests["Nomic-Embed-Text:latest"] == "aaa")
        #expect(digests["qwen3:8b"] == nil, "A provider that reports no digest leaves it unknown.")
        #expect(digests["other"] == nil)
    }

    // MARK: The stored vectors

    /// The first launch of a version that records digests: the index was built
    /// by one that did not. Its vectors stay.
    @Test(.hangGuard)
    func anIndexWithoutARecordedDigestKeepsItsVectors() async throws {
        let fixture = try DigestFixture()
        try await fixture.seed(chunkCount: 5)
        let before = DigestProvider(digest: nil)
        await fixture.coordinator().processPending(using: before, embeddingModel: Self.model)
        #expect(try await fixture.embeddedCount() == 5)
        #expect(try await fixture.recordedDigest() == nil)

        let after = DigestProvider(digest: "v1")
        await fixture.coordinator().processPending(using: after, embeddingModel: Self.model)

        #expect(after.embeddedInputs == 0, "Nothing is embedded again.")
        #expect(try await fixture.recordedDigest() == "v1")
        #expect(try await fixture.embeddedCount() == 5)
    }

    @Test(.hangGuard)
    func aChangedDigestEmbedsEveryChunkAgainExactlyOnce() async throws {
        let fixture = try DigestFixture()
        try await fixture.seed(chunkCount: 7)
        try await fixture.seed(chunkCount: 4)
        let first = DigestProvider(digest: "v1", vector: [1, 0])
        await fixture.coordinator().processPending(using: first, embeddingModel: Self.model)
        #expect(first.embeddedInputs == 11)

        let second = DigestProvider(digest: "v2", vector: [0, 1])
        let coordinator = fixture.coordinator(pageSize: 3)
        await coordinator.processPending(using: second, embeddingModel: Self.model)

        #expect(second.embeddedInputs == 11)
        #expect(try await fixture.recordedDigest() == "v2")
        #expect(try await fixture.embeddedCount() == 11)
        // Every stored vector is the new version's.
        let hits = try await fixture.database.searchVectors(like: [0, 1], model: Self.model)
        #expect(hits.count == 11)
        #expect(hits.allSatisfy { $0 > 0.99 })

        await coordinator.processPending(using: second, embeddingModel: Self.model)
        await fixture.coordinator().processPending(using: second, embeddingModel: Self.model)
        #expect(second.embeddedInputs == 11, "Neither another pass nor a relaunch repeats it.")
    }

    @Test(.hangGuard)
    func anUnknownDigestChangesNothing() async throws {
        let fixture = try DigestFixture()
        try await fixture.seed(chunkCount: 3)
        await fixture.coordinator().processPending(using: DigestProvider(digest: "v1"), embeddingModel: Self.model)

        let silent = DigestProvider(digest: nil)
        await fixture.coordinator().processPending(using: silent, embeddingModel: Self.model)

        #expect(silent.embeddedInputs == 0)
        #expect(try await fixture.recordedDigest() == "v1")
        #expect(try await fixture.embeddedCount() == 3)
    }

    /// The app quit after some of the old vectors were deleted: the new digest
    /// is not recorded yet, so the next pass deletes the rest.
    @Test(.hangGuard)
    func anInterruptedDeletionIsFinishedByTheNextPass() async throws {
        let fixture = try DigestFixture()
        try await fixture.seed(chunkCount: 6)
        await fixture.coordinator().processPending(using: DigestProvider(digest: "v1", vector: [1, 0]), embeddingModel: Self.model)
        #expect(try await fixture.database.deleteEmbeddings(madeBy: Self.model, limit: 2).values.reduce(0, +) == 2)
        #expect(try await fixture.recordedDigest() == "v1")

        let provider = DigestProvider(digest: "v2", vector: [0, 1])
        await fixture.coordinator().processPending(using: provider, embeddingModel: Self.model)

        #expect(provider.embeddedInputs == 6)
        let hits = try await fixture.database.searchVectors(like: [0, 1], model: Self.model)
        #expect(hits.count == 6 && hits.allSatisfy { $0 > 0.99 })
    }

    @Test(.hangGuard)
    func deletingOneModelsVectorsLeavesAnotherModelsAlone() async throws {
        let fixture = try DigestFixture()
        try await fixture.seed(chunkCount: 3)
        await fixture.coordinator().processPending(using: DigestProvider(digest: "v1"), embeddingModel: Self.model)

        #expect(try await fixture.database.deleteEmbeddings(madeBy: "test-embed-large", limit: 100).isEmpty)
        #expect(try await fixture.database.deleteEmbeddings(madeBy: "test", limit: 100).isEmpty)
        #expect(try await fixture.embeddedCount() == 3)
    }

    /// Progress is shown from the coordinator's counts: they must go down with
    /// the deleted vectors, or the source list would say 100% all along.
    @Test(.hangGuard)
    func deletedVectorsAreTakenOffTheProgressCounts() async throws {
        let fixture = try DigestFixture()
        let sourceID = try await fixture.seed(chunkCount: 5)
        await fixture.coordinator().processPending(using: DigestProvider(digest: "v1"), embeddingModel: Self.model)

        let coordinator = fixture.coordinator()
        let failing = DigestProvider(digest: "v2", vector: nil)
        await coordinator.processPending(using: failing, embeddingModel: Self.model)

        #expect(await coordinator.embeddedChunkCounts()[sourceID] == -5)
        #expect(try await fixture.embeddedCount() == 0)
    }

    // MARK: The notice

    @MainActor
    @Test func theFirstDigestIsRecordedSilentlyAndAChangeIsShownUntilDismissed() async throws {
        let preferences = Self.transientPreferences()
        let provider = DigestProvider(chatDigest: "c1", digest: "e1")
        let store = InferenceStore(provider: provider, preferences: preferences)
        store.selectedChatModel = "test-chat"
        store.selectedEmbeddingModel = Self.model

        var indexingRequests = 0
        store.onEmbeddingModelUpdated = { indexingRequests += 1 }

        await store.refresh()
        #expect(store.modelChanges.isEmpty)
        #expect(await store.currentAnswerModelDigests() == AnswerModelDigests(chat: "c1", embedding: "e1"))

        provider.set(chatDigest: "c2", digest: "e1")
        #expect(await store.currentAnswerModelDigests() == AnswerModelDigests(chat: "c2", embedding: "e1"))
        #expect(store.modelChanges == [ModelChange(role: .chat, model: "test-chat")])
        #expect(indexingRequests == 0)

        provider.set(chatDigest: "c2", digest: "e2")
        await store.refresh()
        #expect(store.modelChanges.map(\.role) == [.chat, .embedding])
        await store.refresh()
        #expect(indexingRequests == 1, "Only a change of the embedding model starts an indexing pass, once.")

        // Not dismissed: a relaunch still shows it.
        let relaunched = InferenceStore(provider: provider, preferences: preferences)
        #expect(relaunched.modelChanges.map(\.role) == [.chat, .embedding])
        relaunched.dismissModelChanges()
        await relaunched.refresh()
        #expect(relaunched.modelChanges.isEmpty)
        #expect(InferenceStore(provider: provider, preferences: preferences).modelChanges.isEmpty)
    }

    @MainActor
    @Test func choosingAnotherModelIsNotAChangeOfAModel() async throws {
        let provider = DigestProvider(chatDigest: "c1", digest: "e1")
        let store = InferenceStore(provider: provider, preferences: Self.transientPreferences())
        store.selectedChatModel = "test-chat"
        store.selectedEmbeddingModel = Self.model
        await store.refresh()

        store.selectedChatModel = "other-chat"
        await store.refresh()
        store.selectedChatModel = "test-chat"
        await store.refresh()

        #expect(store.modelChanges.isEmpty)
    }

    @MainActor
    @Test func theLastKnownDigestsServeWhileOllamaIsDown() async throws {
        let provider = DigestProvider(chatDigest: "c1", digest: "e1")
        let store = InferenceStore(provider: provider, preferences: Self.transientPreferences())
        store.selectedChatModel = "test-chat"
        store.selectedEmbeddingModel = Self.model
        await store.refresh()

        provider.set(chatDigest: nil, digest: nil)

        #expect(await store.currentAnswerModelDigests() == AnswerModelDigests(chat: "c1", embedding: "e1"))
        #expect(store.modelChanges.isEmpty)
    }

    // MARK: The response cache

    @Test(arguments: [
        AnswerModelDigests(chat: "c2", embedding: "e1"),
        AnswerModelDigests(chat: "c1", embedding: "e2"),
    ])
    func anAnswerFromAnotherModelVersionIsNotReplayed(changed: AnswerModelDigests) async throws {
        let upstream = CountedAnswers()
        let digests = OSAllocatedUnfairLock(initialState: AnswerModelDigests(chat: "c1", embedding: "e1"))
        let responder = ResponseCachingResponder(
            upstream: upstream,
            cache: InMemoryResponseCache(),
            sourceRevisionProvider: ConstantRevision(),
            selectedModel: { "test-chat" },
            modelDigests: { digests.withLock { $0 } }
        )

        #expect(try await responder.respond(to: "Summarize the plan") == "Answer 1")
        #expect(try await responder.respond(to: "Summarize the plan") == "Answer 1")
        digests.withLock { $0 = changed }
        #expect(try await responder.respond(to: "Summarize the plan") == "Answer 2")
        digests.withLock { $0 = AnswerModelDigests(chat: "c1", embedding: "e1") }
        #expect(try await responder.respond(to: "Summarize the plan") == "Answer 1", "The earlier version is back.")
    }

    private static func transientPreferences() -> UserDefaults {
        let suite = "ModelDigestTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        return preferences
    }
}

private struct DigestFixture {
    let database: MacBrainDatabase

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-digest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
    }

    /// A coordinator as a new launch makes one. It does not wait between
    /// attempts.
    func coordinator(pageSize: Int = 5_000) -> IndexingJobCoordinator {
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.staleVectorDeletionPageSize = pageSize
        return IndexingJobCoordinator(database: database, configuration: configuration, sleep: { _ in })
    }

    @discardableResult
    func seed(chunkCount: Int) async throws -> UUID {
        let sourceID = UUID()
        try await database.save(source: StoredSource(id: sourceID, kind: "appleNotes", displayName: "Fixture"))
        let document = StoredDocument(
            sourceID: sourceID, externalID: "note", title: "Synthetic", text: "Synthetic text", sourceLabel: "Fixture"
        )
        try await database.replace(
            document: document,
            chunks: (0..<chunkCount).map {
                StoredChunk(documentID: document.id, sourceID: sourceID, text: "Passage \($0)", startOffset: $0, endOffset: $0 + 1)
            },
            embeddings: []
        )
        return sourceID
    }

    func embeddedCount() async throws -> Int {
        try await database.embeddingCoverage(indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed"))
            .values.reduce(0) { $0 + $1.embeddedChunkCount }
    }

    func recordedDigest() async throws -> String? {
        try await database.metadata(EmbeddingIndex.modelDigestMetadataPrefix + "test-embed")
    }
}

private extension MacBrainDatabase {
    /// The cosine similarity of every stored vector to `query`.
    func searchVectors(like query: [Float], model: String) async throws -> [Float] {
        try await EmbeddingVectorIndex(clock: ManualSyncClock()).nearest(
            to: query,
            indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: model),
            sourceIDs: nil,
            limit: 1_000,
            from: self
        ).hits.map(\.cosineSimilarity)
    }
}

/// Reports the digests the test sets and answers every embed request with one
/// vector, or fails it when there is none.
private final class DigestProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var chatDigest: String?
    private var digest: String?
    private let vector: [Float]?
    private var inputs = 0

    init(chatDigest: String? = nil, digest: String?, vector: [Float]? = [0.6, 0.8]) {
        self.chatDigest = chatDigest
        self.digest = digest
        self.vector = vector
    }

    var embeddedInputs: Int { lock.withLock { inputs } }

    func set(chatDigest: String?, digest: String?) {
        lock.withLock {
            self.chatDigest = chatDigest
            self.digest = digest
        }
    }

    private var models: [InferenceModel] {
        lock.withLock {
            [
                .init(name: "test-chat", size: nil, parameterSize: nil, quantization: nil, digest: chatDigest),
                .init(name: "other-chat", size: nil, parameterSize: nil, quantization: nil, digest: "other"),
                .init(name: "test-embed", size: nil, parameterSize: nil, quantization: nil, digest: digest),
            ]
        }
    }

    func status() async -> InferenceProviderStatus { .ready(models: models) }

    func modelDigests() async -> ModelDigests? {
        lock.withLock { digest == nil } ? nil : ModelDigests(models)
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        guard let vector else { throw OllamaClientError.server(status: 400, message: "synthetic failure") }
        lock.withLock { inputs += input.count }
        return input.map { _ in InferenceEmbedding(values: vector) }
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor CountedAnswers: ChatResponder {
    private var count = 0

    func respond(to prompt: String) async throws -> String {
        count += 1
        return "Answer \(count)"
    }
}

private struct ConstantRevision: SourceRevisionProviding {
    func currentSourceRevision() async -> String { "sources-v1" }
}
