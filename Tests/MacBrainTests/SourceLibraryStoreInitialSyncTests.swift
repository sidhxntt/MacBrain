import Foundation
import Testing
@testable import MacBrain

struct SourceLibraryStoreInitialSyncTests {
    /// During setup the sources are connected while the model is downloaded.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func indexingStartsAtOnceWhenTheModelArrives() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-model-\(UUID().uuidString)")
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"), database: database)
        try await repository.bootstrap()
        let store = SourceLibraryStore(
            repository: repository,
            coordinator: LocalSourceCoordinator(
                repository: repository, indexingJobs: IndexingJobCoordinator(database: database),
                connectors: [StoreInitialSyncConnector()]
            ),
            database: database
        )
        var isMissing = true
        store.configureAutomaticIndexing(
            using: StoreInitialSyncProvider(), selectedEmbeddingModel: { "test-embed" },
            isEmbeddingModelMissing: { isMissing }
        )
        store.addAndSync(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())
        while store.records.first?.status != .ready { try await Task.sleep(for: .milliseconds(10)) }
        await store.waitForBackgroundIndexing()
        #expect(!store.isBuildingSemanticIndex)
        let before = try #require(store.indexHealthBySourceID.values.first?.embeddingCoverage)
        #expect(before.embeddedChunkCount == 0)

        isMissing = false
        store.startBackgroundIndexing()
        await store.waitForBackgroundIndexing()
        await store.reload()
        let after = try #require(store.indexHealthBySourceID.values.first?.embeddingCoverage)
        #expect(after.embeddedChunkCount == after.targetChunkCount)
        #expect(after.embeddedChunkCount > 0)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func addAndSyncDrainsQueuedEnrichmentAfterTheVerifiedCommit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macbrain-store-initial-sync-" + UUID().uuidString,
            isDirectory: true
        )
        let database = try MacBrainDatabase(
            url: directory.appendingPathComponent("macbrain.sqlite")
        )
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let indexingJobs = IndexingJobCoordinator(database: database)
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: indexingJobs,
            connectors: [StoreInitialSyncConnector()]
        )
        let store = SourceLibraryStore(
            repository: repository,
            coordinator: coordinator,
            database: database
        )
        store.configureAutomaticIndexing(
            using: StoreInitialSyncProvider(),
            selectedEmbeddingModel: { "test-embed" }
        )

        store.addAndSync(
            kind: .appleNotes,
            displayName: "Apple Notes",
            configuration: .init()
        )
        while store.isSyncing(kind: .appleNotes)
            || store.records.first?.status == .syncing
        {
            try Task.checkCancellation()
            await Task.yield()
        }
        // Enrichment runs in the background once the commit is verified; it
        // no longer holds the syncing state, so wait for it on its own.
        await store.waitForBackgroundIndexing()
        await indexingJobs.waitUntilIdle()

        let record = try #require(store.records.first)
        let jobs = try await database.indexingJobs(sourceID: record.id)
        #expect(record.status == .ready)
        #expect(jobs.count == 2)
        #expect(jobs.allSatisfy { $0.state == .completed })
        #expect(try await database.nearest(to: [0.25, 0.75], indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed"), limit: 1).count == 1)
    }

    /// With Ollama slow, down or hung, adding a source must not show it as
    /// syncing, block a manual re-sync, or block adding another source of the
    /// same kind for as long as embedding takes.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func addAndSyncReleasesTheSyncingStateWhileEmbeddingIsStillRunning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macbrain-store-initial-sync-" + UUID().uuidString,
            isDirectory: true
        )
        let database = try MacBrainDatabase(
            url: directory.appendingPathComponent("macbrain.sqlite")
        )
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: IndexingJobCoordinator(database: database),
            connectors: [StoreInitialSyncConnector()]
        )
        let store = SourceLibraryStore(
            repository: repository,
            coordinator: coordinator,
            database: database
        )
        let provider = HeldEmbeddingProvider()
        store.configureAutomaticIndexing(using: provider, selectedEmbeddingModel: { "test-embed" })

        store.addAndSync(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())
        // The embed request has arrived and is not answered.
        try await provider.hold.waitUntilRequested()
        while store.isSyncing(kind: .appleNotes) || store.records.first?.status == .syncing {
            try await Task.sleep(for: .milliseconds(5))
        }

        let record = try #require(store.records.first)
        #expect(record.status == .ready)
        #expect(!store.isSyncing(record))
        #expect(!store.isSyncing(kind: .appleNotes))
        #expect(store.isBuildingSemanticIndex)
        let embeddingJob = try #require(try await database.indexingJobs(sourceID: record.id).first { $0.kind == .embedding })
        #expect(embeddingJob.state == .processing)
        #expect(try await database.nearest(to: [0.25, 0.75], indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed"), limit: 1).isEmpty)

        await provider.hold.release()
        await store.waitForBackgroundIndexing()
        #expect(!store.isBuildingSemanticIndex)
        #expect(try await database.indexingJobs(sourceID: record.id).allSatisfy { $0.state == .completed })
        #expect(try await database.nearest(to: [0.25, 0.75], indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed"), limit: 1).count == 1)
    }
}

/// An embedding provider that does not answer until the test releases it.
private struct HeldEmbeddingProvider: InferenceProvider {
    let hold = Hold()

    actor Hold {
        private var isRequested = false
        private var isReleased = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func waitUntilReleased() async {
            isRequested = true
            guard !isReleased else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        /// Polls, so a request that never comes ends at the test's time limit.
        nonisolated func waitUntilRequested() async throws {
            while await !wasRequested() {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        private func wasRequested() -> Bool { isRequested }

        func release() {
            isReleased = true
            releaseWaiters.forEach { $0.resume() }
            releaseWaiters = []
        }
    }

    func status() async -> InferenceProviderStatus { .ready(models: []) }

    func streamChat(
        model: String,
        messages: [InferenceChatMessage]
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(
        model: String,
        input: [String]
    ) async throws -> [InferenceEmbedding] {
        await hold.waitUntilReleased()
        return input.map { _ in InferenceEmbedding(values: [0.25, 0.75]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private struct StoreInitialSyncConnector: SourceConnector {
    let kind = SourceConnectorKind.appleNotes

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        [
            ConnectorDocument(
                connectorID: record.id,
                externalID: "initial-note",
                title: "Initial note",
                text: "INITIAL-ENRICHMENT is immediately indexed",
                sourceLabel: "Apple Notes"
            )
        ]
    }
}

private struct StoreInitialSyncProvider: InferenceProvider {
    func status() async -> InferenceProviderStatus { .ready(models: []) }

    func streamChat(
        model: String,
        messages: [InferenceChatMessage]
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(
        model: String,
        input: [String]
    ) async throws -> [InferenceEmbedding] {
        input.map { _ in InferenceEmbedding(values: [0.25, 0.75]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
