import Foundation
import SQLite3
import Testing
@testable import NotchBrain

/// Upgrading the keyword index and the chunker must never leave a source
/// unsearchable: existing chunks are re-indexed in place by the migration, and
/// each source is re-chunked inside its next verified commit.
@Suite(.serialized)
struct ChunkerUpgradeTests {
    @Test
    func migrationReindexesExistingChunksAndKeepsTheSourceVerified() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let legacy = try await fixture.makeSchema13Database()

        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()

        // Migration 15 is this upgrade; later migrations may follow it.
        #expect(await database.schemaVersion >= 15)
        #expect(try fixture.scalar("SELECT COUNT(*) FROM schema_migrations WHERE version = 15") == 1)
        #expect(try fixture.scalar("SELECT COUNT(*) FROM chunks_fts WHERE chunks_fts MATCH 'title:planning'")
            == legacy.longDocumentChunkIDs.count)
        // The old fixed-window chunks are still there, verified and searchable
        // through the new index, including by word forms the old one missed.
        let health = try #require(await database.verifiedIndexHealth(sourceID: fixture.sourceID))
        #expect(health.chunkCount == legacy.longDocumentChunkIDs.count + 1)
        #expect(try fixture.chunkIDs(documentID: fixture.longDocument.id) == legacy.longDocumentChunkIDs)
        #expect(try await database.searchChunks(matching: "TAIL-MARKER-88").map(\.id.uuidString)
            == [legacy.longDocumentChunkIDs.last])
        #expect(try await database.searchChunks(matching: "renewal").map(\.id.uuidString)
            == [legacy.shortDocumentChunkID])
        #expect(try await database.searchChunks(matching: "Nila").map(\.id.uuidString)
            == [legacy.shortDocumentChunkID])
        #expect(try await database.searchChunks(matching: "sender").isEmpty)
        #expect(try fixture.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name IN ('chunks_fts_content_chunk_id_index', 'documents_chunker_version_index')") == 2)
        #expect(try await database.sourceIDsWithOutdatedChunks() == [fixture.sourceID])
    }

    @Test
    func nextCommitRechunksUnchangedDocumentsAndDropsTheirOldEmbeddings() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let legacy = try await fixture.makeSchema13Database()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()
        for chunkID in legacy.longDocumentChunkIDs + [legacy.shortDocumentChunkID] {
            try await database.upsert(StoredEmbedding(
                chunkID: try #require(UUID(uuidString: chunkID)),
                vector: [1, 0],
                indexIdentifier: "test-embed"
            ))
        }

        // The connector reports exactly the documents it reported before.
        let committed = try await database.commitSourceGeneration(
            record: fixture.record,
            documents: [fixture.longDocument, fixture.shortDocument],
            health: fixture.health
        )

        let expected = DocumentChunker().chunks(for: fixture.longDocument).map(\.id.uuidString)
        let rechunked = try fixture.chunkIDs(documentID: fixture.longDocument.id)
        #expect(Set(rechunked) == Set(expected))
        #expect(Set(rechunked).isDisjoint(with: legacy.longDocumentChunkIDs))
        #expect(committed.chunkCount == expected.count + 1)
        #expect(try await database.verifiedIndexHealth(sourceID: fixture.sourceID) == committed)
        #expect(try await database.sourceIDsWithOutdatedChunks().isEmpty)
        #expect(try await database.searchChunks(matching: "TAIL-MARKER-88").count == 1)
        // Embeddings of replaced chunks are gone with them; the short document
        // splits the same way, so its chunk and embedding survive.
        #expect(try fixture.scalar("SELECT COUNT(*) FROM embeddings") == 1)
        #expect(try fixture.scalar("SELECT COUNT(*) FROM embeddings WHERE chunk_id = '\(legacy.shortDocumentChunkID)'") == 1)
        #expect(try fixture.chunkIDs(documentID: fixture.shortDocument.id) == [legacy.shortDocumentChunkID])
        #expect(try fixture.scalar("SELECT COUNT(*) FROM chunks_fts_content") == expected.count + 1)
    }

    @Test
    func reconciledCommitRechunksFilesTheScanDidNotReport() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let legacy = try await fixture.makeSchema13Database()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()

        // A file-backed scan found both files present and neither changed.
        let committed = try await database.commitReconciledSourceGeneration(
            record: fixture.record,
            changedDocuments: [],
            presentExternalIDs: [fixture.longDocument.externalID, fixture.shortDocument.externalID],
            health: fixture.health
        )

        let expected = DocumentChunker().chunks(for: fixture.longDocument).map(\.id.uuidString)
        #expect(Set(try fixture.chunkIDs(documentID: fixture.longDocument.id)) == Set(expected))
        #expect(try fixture.chunkIDs(documentID: fixture.shortDocument.id) == [legacy.shortDocumentChunkID])
        #expect(committed.chunkCount == expected.count + 1)
        #expect(try await database.verifiedIndexHealth(sourceID: fixture.sourceID) == committed)
        #expect(try await database.sourceIDsWithOutdatedChunks().isEmpty)
    }

    @Test
    func failedCommitLeavesTheOldChunksVerifiedAndSearchable() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let legacy = try await fixture.makeSchema13Database()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()

        await #expect(throws: NotchBrainDatabaseError.injectedFailure) {
            _ = try await database.commitSourceGeneration(
                record: fixture.record,
                documents: [fixture.longDocument, fixture.shortDocument],
                health: fixture.health,
                failurePoint: .afterDocuments
            )
        }

        #expect(try fixture.chunkIDs(documentID: fixture.longDocument.id) == legacy.longDocumentChunkIDs)
        #expect(try await database.verifiedIndexHealth(sourceID: fixture.sourceID) != nil)
        #expect(try await database.searchChunks(matching: "TAIL-MARKER-88").count == 1)
        #expect(try await database.sourceIDsWithOutdatedChunks() == [fixture.sourceID])
    }

    @Test
    func rechunkPagesThroughMoreDocumentsThanOnePageHolds() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let documents = (1...1_100).map { index in
            StoredDocument(
                sourceID: fixture.sourceID,
                externalID: "note-\(index)",
                title: "Note \(index)",
                text: "Short note number \(index).",
                sourceLabel: "Apple Notes"
            )
        }
        _ = try await database.commitSourceGeneration(record: fixture.record, documents: documents, health: fixture.health)
        try fixture.execute("UPDATE documents SET chunker_version = 1")
        #expect(try await database.sourceIDsWithOutdatedChunks() == [fixture.sourceID])

        let committed = try await database.commitSourceGeneration(
            record: fixture.record,
            documents: documents,
            health: fixture.health
        )

        #expect(try fixture.scalar("SELECT COUNT(*) FROM documents WHERE chunker_version != \(DocumentChunker.version)") == 0)
        #expect(committed.chunkCount == 1_100)
        #expect(try await database.verifiedIndexHealth(sourceID: fixture.sourceID) == committed)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func launchResyncsSourcesWhoseChunksPredateTheCurrentChunker() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let repository = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let connector = CountingNotesConnector()
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector])
        let record = try await coordinator.create(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())
        _ = try await coordinator.sync(id: record.id)
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator, database: database)

        // Nothing is outdated, so launching does not resync.
        await store.startAutomaticRefreshAndWait()
        await store.stopAutomaticRefreshAndWait()
        #expect(await connector.syncCount == 1)

        try fixture.execute("UPDATE documents SET chunker_version = 1")
        #expect(await repository.sourceIDsWithOutdatedChunks() == [record.id])

        await store.startAutomaticRefreshAndWait()
        await store.stopAutomaticRefreshAndWait()

        #expect(await connector.syncCount == 2)
        #expect(await repository.sourceIDsWithOutdatedChunks().isEmpty)
        #expect(await repository.verifiedIndexHealth(for: record.id) != nil)
    }
}

/// The chunker upgrade and the embedding backfill meet here: re-chunking
/// replaces chunk rows, their vectors go with them, and nothing but the
/// backfill puts vectors on the new rows.
struct ChunkerUpgradeEmbeddingTests {
    private static let model = "test-embed"

    @Test(.timeLimit(.minutes(1)))
    func chunksReplacedByARechunkAreReembeddedByTheBackfillWithoutAnEnqueue() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let legacy = try await fixture.makeSchema13Database()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: Self.model)
        let jobs = IndexingJobCoordinator(database: database, configuration: .init(), sleep: { _ in })
        let legacyChunkCount = legacy.longDocumentChunkIDs.count + 1

        // Before the upgrade's resync: the old chunks are embedded, except the
        // one the model refuses, which is set aside.
        await jobs.processPending(
            using: UpgradeEmbeddingProvider(refusedMarker: "TAIL-MARKER-88"),
            embeddingModel: Self.model
        )
        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[fixture.sourceID] == EmbeddingCoverage(
            embeddedChunkCount: legacyChunkCount - 1,
            liveChunkCount: legacyChunkCount,
            skippedChunkCount: 1
        ))
        #expect(try fixture.scalar("SELECT COUNT(*) FROM embedding_failures") == 1)

        // The sync after the chunker changed. The commit re-chunks the long
        // document; this test never enqueues a job for it.
        let committed = try await database.commitSourceGeneration(
            record: fixture.record,
            documents: [fixture.longDocument, fixture.shortDocument],
            health: fixture.health
        )
        let rechunked = try fixture.chunkIDs(documentID: fixture.longDocument.id)
        #expect(Set(rechunked).isDisjoint(with: legacy.longDocumentChunkIDs))
        // The replaced chunks took their vectors and the failure marker with
        // them. Only the short document, which splits as before, has a vector.
        #expect(try fixture.scalar("SELECT COUNT(*) FROM embedding_failures") == 0)
        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[fixture.sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 1, liveChunkCount: committed.chunkCount))
        let jobsBeforeThePass = try await database.indexingJobs(sourceID: fixture.sourceID)
        #expect(jobsBeforeThePass.map(\.state) == [.completed])

        // The next pass finds the new chunks by itself and embeds them all.
        let provider = UpgradeEmbeddingProvider()
        await jobs.processPending(using: provider, embeddingModel: Self.model)

        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[fixture.sourceID]
            == EmbeddingCoverage(embeddedChunkCount: committed.chunkCount, liveChunkCount: committed.chunkCount))
        #expect(await provider.embeddedTextCount == committed.chunkCount - 1)
        let jobsAfterThePass = try await database.indexingJobs(sourceID: fixture.sourceID)
        #expect(jobsAfterThePass.map(\.kind) == [.embedding, .embedding])
        #expect(jobsAfterThePass.allSatisfy { $0.state == .completed })
        // Keyword search and verification are as the commit left them.
        #expect(try await database.verifiedIndexHealth(sourceID: fixture.sourceID) == committed)
        #expect(try await database.searchChunks(matching: "TAIL-MARKER-88").count == 1)
    }

    /// Launch does both jobs: it resyncs sources whose chunks predate the
    /// current chunker, and it runs the embedding pass that gives every chunk
    /// a vector.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func launchResyncsOutdatedSourcesAndEmbedsTheirChunks() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let repository = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let connector = CountingNotesConnector()
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: IndexingJobCoordinator(database: database),
            connectors: [connector]
        )
        let record = try await coordinator.create(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())
        _ = try await coordinator.sync(id: record.id)
        try fixture.execute("UPDATE documents SET chunker_version = 1")
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator, database: database)
        store.configureAutomaticIndexing(using: UpgradeEmbeddingProvider(), selectedEmbeddingModel: { Self.model })
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: Self.model)
        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[record.id]?.embeddedChunkCount == 0)

        await store.startAutomaticRefreshAndWait()
        await store.waitForBackgroundIndexing()
        await store.stopAutomaticRefreshAndWait()

        #expect(await connector.syncCount == 2)
        #expect(await repository.sourceIDsWithOutdatedChunks().isEmpty)
        let coverage = try #require(try await database.embeddingCoverage(indexIdentifier: identifier)[record.id])
        #expect(coverage.liveChunkCount > 0)
        #expect(coverage.isComplete)
        #expect(store.indexHealthBySourceID[record.id]?.embeddingCoverage == coverage)
    }
}

extension ChunkerUpgradeEmbeddingTests {
    /// A folder whose files did not change normally takes the "nothing
    /// changed" shortcut, which skips the verified commit. After a chunker
    /// update it must not: the next refresh re-chunks through the verified
    /// commit, the backfill embeds the new chunks, and the old generation
    /// answers questions until then.
    @Test(.timeLimit(.minutes(1)))
    func anUnchangedFolderIsRechunkedAndReembeddedAfterAChunkerUpdate() async throws {
        let model = "test-embed"
        let fixture = try ChunkerUpgradeFixture()
        let folder = fixture.directory.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(fixture.longDocument.text.utf8).write(to: folder.appendingPathComponent("planning.md"))
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let repository = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let jobs = IndexingJobCoordinator(database: database, configuration: .init(), sleep: { _ in })
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: jobs,
            connectors: [FolderConnector()]
        )
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Vault",
            configuration: .init(localPath: folder.path)
        )
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: model)

        _ = try await coordinator.sync(id: record.id)
        let currentChunkIDs = try fixture.chunkIDs(sourceID: record.id)
        #expect(currentChunkIDs.count > 1)
        // The source takes the shortcut while nothing changes.
        let indexedHealth = try #require(await repository.verifiedIndexHealth(for: record.id))
        _ = try await coordinator.sync(id: record.id)
        #expect(await repository.verifiedIndexHealth(for: record.id)?.lastVerifiedAt == indexedHealth.lastVerifiedAt)

        // The index as an older chunker left it: other chunks, all embedded,
        // in documents marked with the older version.
        var legacyChunkIDs: [String] = []
        for chunkID in currentChunkIDs {
            let legacyID = UUID().uuidString
            legacyChunkIDs.append(legacyID)
            try fixture.execute("DELETE FROM embeddings WHERE chunk_id = '\(chunkID)'")
            try fixture.execute("UPDATE chunks SET id = '\(legacyID)' WHERE id = '\(chunkID)'")
            try fixture.execute("UPDATE chunks_fts SET chunk_id = '\(legacyID)' WHERE chunk_id = '\(chunkID)'")
        }
        try fixture.execute("UPDATE documents SET chunker_version = 1 WHERE source_id = '\(record.id.uuidString)'")
        await jobs.processPending(using: UpgradeEmbeddingProvider(), embeddingModel: model)
        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[record.id]?.isComplete == true)
        let legacyHealth = try #require(await repository.verifiedIndexHealth(for: record.id))

        // Invalidating the index format keeps the old generation answering,
        // and refuses the shortcut.
        try await repository.invalidateIndexFormat(for: record.id)
        #expect(await repository.verifiedIndexHealth(for: record.id) == legacyHealth)
        #expect(try await database.searchChunks(matching: "TAIL-MARKER-88").map(\.id.uuidString).allSatisfy(legacyChunkIDs.contains))
        #expect(try await database.searchChunks(matching: "TAIL-MARKER-88").count == 1)
        var unchanged = try #require(await repository.record(id: record.id))
        unchanged.lastSuccessfulSync = .now
        #expect(try await repository.confirmUnchangedSourceGeneration(record: unchanged) == nil)

        // The next refresh re-chunks through the verified commit ...
        let refreshed = try await coordinator.sync(id: record.id)
        #expect(refreshed.status == .ready)
        let rechunkedHealth = try #require(await repository.verifiedIndexHealth(for: record.id))
        #expect(try #require(rechunkedHealth.lastVerifiedAt) > (try #require(legacyHealth.lastVerifiedAt)))
        #expect(await repository.sourceIDsWithOutdatedChunks().isEmpty)
        let rechunkedIDs = try fixture.chunkIDs(sourceID: record.id)
        #expect(Set(rechunkedIDs) == Set(currentChunkIDs))
        #expect(Set(rechunkedIDs).isDisjoint(with: legacyChunkIDs))
        #expect(try await database.searchChunks(matching: "TAIL-MARKER-88").count == 1)
        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[record.id]?.embeddedChunkCount == 0)

        // ... and the embedding pass gives every new chunk a vector.
        let provider = UpgradeEmbeddingProvider()
        await jobs.processPending(using: provider, embeddingModel: model)
        #expect(await provider.embeddedTextCount == rechunkedIDs.count)
        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[record.id]?.isComplete == true)

        // With the index current again, an unchanged refresh takes the shortcut.
        _ = try await coordinator.sync(id: record.id)
        #expect(await repository.verifiedIndexHealth(for: record.id)?.lastVerifiedAt == rechunkedHealth.lastVerifiedAt)
    }
}


extension ChunkerUpgradeEmbeddingTests {
    /// Launch recovery can run a first index of a large folder for many
    /// minutes. The launch indexing pass must not wait for it: sources that
    /// are already indexed get their vectors meanwhile.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func launchEmbedsOtherSourcesWhileRecoveryRunsALongFirstIndex() async throws {
        let model = "test-embed"
        let fixture = try ChunkerUpgradeFixture()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let repository = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let longIndex = BlockingCalendarConnector()
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: IndexingJobCoordinator(database: database),
            connectors: [CountingNotesConnector(), longIndex]
        )
        let indexed = try await coordinator.create(kind: .appleNotes, displayName: "Apple Notes", configuration: .init())
        _ = try await coordinator.sync(id: indexed.id)
        // Interrupted during its first index, so launch recovery restarts it.
        var interrupted = ConnectorRecord(kind: .calendar, displayName: "Apple Calendar", configuration: .init())
        interrupted.status = .syncing
        try await repository.save(interrupted)

        let store = SourceLibraryStore(repository: repository, coordinator: coordinator, database: database)
        store.configureAutomaticIndexing(using: UpgradeEmbeddingProvider(), selectedEmbeddingModel: { model })
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: model)
        store.startAutomaticRefresh()
        await longIndex.waitUntilStarted()

        var isEmbedded = false
        for _ in 0..<500 where !isEmbedded {
            isEmbedded = try await database.embeddingCoverage(indexIdentifier: identifier)[indexed.id]?.isComplete == true
            if !isEmbedded { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(isEmbedded)
        #expect(await longIndex.isFinished == false)

        await longIndex.finish()
        for _ in 0..<500 where await repository.record(id: interrupted.id)?.status != .ready {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await repository.record(id: interrupted.id)?.status == .ready)
        await store.stopAutomaticRefreshAndWait()
    }
}

extension ChunkerUpgradeEmbeddingTests {
    /// The coordinator itself notices documents split by an older chunker
    /// before it scans a file-backed source, with no other caller involved:
    /// the scan is handed no fingerprints, reads every file, and the commit
    /// re-chunks and queues all of it for embedding.
    @Test(.timeLimit(.minutes(1)))
    func theCoordinatorInvalidatesAnOutdatedFolderBeforeScanningIt() async throws {
        let fixture = try ChunkerUpgradeFixture()
        let folder = fixture.directory.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(fixture.longDocument.text.utf8).write(to: folder.appendingPathComponent("planning.md"))
        try Data(fixture.shortDocument.text.utf8).write(to: folder.appendingPathComponent("contract.md"))
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let repository = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let connector = FingerprintRecordingFolderConnector()
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: IndexingJobCoordinator(database: database),
            connectors: [connector]
        )
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Vault",
            configuration: .init(localPath: folder.path)
        )
        _ = try await coordinator.sync(id: record.id)
        let indexedHealth = try #require(await repository.verifiedIndexHealth(for: record.id))
        _ = try await coordinator.sync(id: record.id)
        // The second sync trusted both fingerprints and took the shortcut.
        #expect(connector.knownFingerprintCounts == [0, 2])
        #expect(await repository.verifiedIndexHealth(for: record.id)?.lastVerifiedAt == indexedHealth.lastVerifiedAt)

        try fixture.execute("UPDATE documents SET chunker_version = 1 WHERE source_id = '\(record.id.uuidString)'")
        let jobsBefore = try await database.indexingJobs(sourceID: record.id).count
        _ = try await coordinator.sync(id: record.id)

        #expect(connector.knownFingerprintCounts == [0, 2, 0])
        #expect(await repository.sourceIDsWithOutdatedChunks().isEmpty)
        #expect(try #require(await repository.verifiedIndexHealth(for: record.id)?.lastVerifiedAt)
            > (try #require(indexedHealth.lastVerifiedAt)))
        #expect(try await database.indexingJobs(sourceID: record.id).count > jobsBefore)
        #expect(await repository.record(id: record.id)?.configuration.fileFingerprints.count == 2)
    }
}

/// The folder connector, recording how many fingerprints each scan was given.
private final class FingerprintRecordingFolderConnector: FileBackedSourceConnector, @unchecked Sendable {
    let kind: SourceConnectorKind = .folder
    var fingerprintsListEveryPresentDocument: Bool { true }
    private let folder = FolderConnector()
    private let lock = NSLock()
    private var counts: [Int] = []

    var knownFingerprintCounts: [Int] { lock.withLock { counts } }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await scan(record: record).changedDocuments
    }

    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult {
        lock.withLock { counts.append(record.configuration.fileFingerprints.count) }
        return try await folder.scan(record: record)
    }
}

/// A first index that runs until the test lets it finish.
private actor BlockingCalendarConnector: SourceConnector {
    nonisolated let kind = SourceConnectorKind.calendar
    private var release: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasStarted = false
    private(set) var isFinished = false

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        hasStarted = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters.removeAll()
        if !isFinished {
            await withCheckedContinuation { release = $0 }
        }
        return [ConnectorDocument(
            connectorID: record.id,
            externalID: "event-1",
            title: "Planning review",
            text: "LONG-INDEX-MARKER",
            sourceLabel: "Apple Calendar"
        )]
    }

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func finish() {
        isFinished = true
        release?.resume()
        release = nil
    }
}

/// Embeds everything, except input that contains `refusedMarker`.
private struct UpgradeEmbeddingProvider: InferenceProvider {
    var refusedMarker: String?
    private let counter = Counter()

    actor Counter {
        private(set) var count = 0
        func add(_ amount: Int) { count += amount }
    }

    var embeddedTextCount: Int {
        get async { await counter.count }
    }

    func status() async -> InferenceProviderStatus { .ready(models: []) }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        if let refusedMarker, input.contains(where: { $0.contains(refusedMarker) }) {
            throw OllamaClientError.server(status: 400, message: "invalid input")
        }
        await counter.add(input.count)
        return input.map { _ in InferenceEmbedding(values: [0.6, 0.8]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor CountingNotesConnector: SourceConnector {
    nonisolated let kind = SourceConnectorKind.appleNotes
    private(set) var syncCount = 0

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        syncCount += 1
        return [
            ConnectorDocument(
                connectorID: record.id,
                externalID: "note-1",
                title: "Launch note",
                text: "RESYNC-MARKER-12 is indexed.",
                sourceLabel: "Apple Notes"
            )
        ]
    }
}

private struct LegacyIndex {
    let longDocumentChunkIDs: [String]
    let shortDocumentChunkID: String
}

private struct ChunkerUpgradeFixture {
    let directory: URL
    let databaseURL: URL
    let sourceID = UUID()
    let timestamp = Date(timeIntervalSince1970: 1_780_000_000)
    let longDocument: StoredDocument
    let shortDocument: StoredDocument

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "notchbrain-chunker-upgrade-" + UUID().uuidString,
            isDirectory: true
        )
        databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        let paragraphs = (1...40).map { "Paragraph \($0) records one decision from the planning review." }
        longDocument = StoredDocument(
            sourceID: sourceID,
            externalID: "long-note",
            title: "Planning review",
            text: paragraphs.joined(separator: "\n\n") + "\n\nTAIL-MARKER-88 closes the review.",
            sourceLabel: "Apple Notes"
        )
        shortDocument = StoredDocument(
            sourceID: sourceID,
            externalID: "short-mail",
            title: "Contract",
            text: "We are renewing the contract next month.",
            sourceLabel: "Apple Notes",
            metadata: ["sender": "Nila Quill", "messageID": "MSG-1"]
        )
    }

    var record: ConnectorRecord {
        ConnectorRecord(
            id: sourceID,
            kind: .folder,
            displayName: "Vault",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: timestamp
        )
    }

    var health: ConnectorIndexHealth {
        ConnectorIndexHealth(
            sourceID: sourceID,
            contentRevision: "r1",
            initialSyncCompleted: true,
            lastSuccessfulSync: timestamp,
            lastVerifiedAt: timestamp
        )
    }

    /// Builds the database an existing user has before this upgrade: schema
    /// 13, a single-column keyword index, and a long document cut into fixed
    /// 1,200-unit windows that overlap by 160.
    func makeSchema13Database() async throws -> LegacyIndex {
        let shortChunkID = try await indexWithCurrentSchema()

        let text = Array(longDocument.text.utf16)
        var windows: [(id: String, start: Int, end: Int)] = []
        var start = 0
        while start < text.count {
            let end = min(start + 1_200, text.count)
            windows.append((UUID().uuidString, start, end))
            guard end < text.count else { break }
            start = end - 160
        }

        try withConnection { connection in
            try run("DELETE FROM chunks WHERE document_id = '\(longDocument.id.uuidString)'", on: connection)
            for window in windows {
                let body = String(decoding: text[window.start..<window.end], as: UTF16.self)
                try run(
                    "INSERT INTO chunks(id, document_id, source_id, text, start_offset, end_offset, is_deleted) VALUES ('\(window.id)', '\(longDocument.id.uuidString)', '\(sourceID.uuidString)', '\(body)', \(window.start), \(window.end), 0)",
                    on: connection
                )
            }
            try run("DROP TABLE chunks_fts", on: connection)
            try run("CREATE VIRTUAL TABLE chunks_fts USING fts5(chunk_id UNINDEXED, normalized_text)", on: connection)
            try run("CREATE INDEX chunks_fts_content_chunk_id_index ON chunks_fts_content(c0)", on: connection)
            try run(
                "INSERT INTO chunks_fts(chunk_id, normalized_text) SELECT c.id, lower(d.title || ' ' || CAST(d.metadata AS TEXT) || ' ' || c.text) FROM chunks c JOIN documents d ON d.id = c.document_id",
                on: connection
            )
            try run("UPDATE source_index_state SET chunk_count = (SELECT COUNT(*) FROM chunks)", on: connection)
            try run("DROP INDEX documents_chunker_version_index", on: connection)
            try run("DROP INDEX chunks_source_chunk_index", on: connection)
            try run("ALTER TABLE documents DROP COLUMN chunker_version", on: connection)
            // What migrations 14 and 23 add does not exist at schema 13 either.
            try run("DROP INDEX embeddings_identifier_chunk_index", on: connection)
            try run("DROP INDEX chunks_live_source_index", on: connection)
            try run("DROP INDEX documents_deleted_index", on: connection)
            try run("DROP TABLE embedding_failures", on: connection)
            // Nor the column migration 28 adds.
            try run("ALTER TABLE messages DROP COLUMN grounding_chunk_ids", on: connection)
            try run("DELETE FROM schema_migrations WHERE version > 13", on: connection)
            try run("PRAGMA user_version = 13", on: connection)
        }
        return LegacyIndex(longDocumentChunkIDs: windows.map(\.id), shortDocumentChunkID: shortChunkID)
    }

    private func indexWithCurrentSchema() async throws -> String {
        let database = try NotchBrainDatabase(url: databaseURL)
        _ = try await database.commitSourceGeneration(
            record: record,
            documents: [longDocument, shortDocument],
            health: health
        )
        return try #require(try await database.searchChunks(matching: "renewing").first).id.uuidString
    }

    func chunkIDs(documentID: UUID) throws -> [String] {
        try strings("SELECT id FROM chunks WHERE document_id = '\(documentID.uuidString)' ORDER BY start_offset")
    }

    func chunkIDs(sourceID: UUID) throws -> [String] {
        try strings("SELECT id FROM chunks WHERE source_id = '\(sourceID.uuidString)' ORDER BY start_offset")
    }

    func scalar(_ sql: String) throws -> Int {
        Int(try strings(sql).first ?? "") ?? -1
    }

    func execute(_ sql: String) throws {
        try withConnection { try run(sql, on: $0) }
    }

    private func strings(_ sql: String) throws -> [String] {
        try withConnection { connection in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
                throw UpgradeFixtureError.sqlite(String(cString: sqlite3_errmsg(connection)))
            }
            defer { sqlite3_finalize(statement) }
            var values: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                values.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
            }
            return values
        }
    }

    private func withConnection<Result>(_ body: (OpaquePointer) throws -> Result) throws -> Result {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let connection else {
            throw UpgradeFixtureError.sqlite("could not open the fixture database")
        }
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 5_000)
        return try body(connection)
    }

    private func run(_ sql: String, on connection: OpaquePointer) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw UpgradeFixtureError.sqlite(String(cString: sqlite3_errmsg(connection)))
        }
    }
}

private enum UpgradeFixtureError: Error {
    case sqlite(String)
}
