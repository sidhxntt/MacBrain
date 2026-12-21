import Foundation
import os
import Testing
@testable import NotchBrain

/// Reproduces the measured embedding failures on synthetic data: one huge
/// `/api/embed` request per sync, several sources at once, failed jobs that
/// were never retried, and vectors lost when a re-sync replaced chunks.
struct EmbeddingBackfillTests {
    private static let model = "test-embed"

    @Test(.timeLimit(.minutes(1)))
    func largeJobIsEmbeddedInBatchesOfThirtyTwo() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 100)
        let chunkIDs = try await fixture.database.chunksMissingEmbedding(
            sourceID: sourceID,
            indexIdentifier: Self.model,
            limit: 1_000
        ).map(\.chunkID)
        let coordinator = IndexingJobCoordinator(database: fixture.database)
        let provider = ScriptedEmbeddingProvider()

        await coordinator.enqueue(sourceID: sourceID, changedChunkIDs: chunkIDs)
        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(await provider.log.batchSizes == [32, 32, 32, 4])
        #expect(await provider.log.maximumInFlight == 1)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 100, liveChunkCount: 100))
        let jobs = try await fixture.database.indexingJobs(sourceID: sourceID)
        #expect(jobs.count == 2)
        #expect(jobs.allSatisfy { $0.state == .completed })
    }

    @Test(.timeLimit(.minutes(1)))
    func runnerCrashIsRetriedWithExponentialBackoff() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 40)
        let delays = DelayLog()
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { await delays.record($0) }
        )
        // The two failure shapes measured on a real machine: Ollama's runner
        // dropping the request, then Ollama itself briefly unreachable.
        let provider = ScriptedEmbeddingProvider { call, _ in
            if call == 1 {
                throw OllamaClientError.server(
                    status: 500,
                    message: "do embedding request: Post \"http://127.0.0.1:61465/v1/embeddings\": EOF"
                )
            }
            if call == 2 { throw OllamaClientError.connection("connection reset by peer") }
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(await delays.delays == [.seconds(2), .seconds(4)])
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
        let job = try #require(try await fixture.embeddingJobs(sourceID).first)
        #expect(job.state == .completed)
        #expect(job.attempts == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    func exhaustedAttemptsFailTheJobKeepProgressAndTheNextLaunchFinishesIt() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 70)
        let delays = DelayLog()
        let firstLaunch = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { await delays.record($0) }
        )
        let crashingProvider = ScriptedEmbeddingProvider { call, _ in
            if call > 1 { throw OllamaClientError.connection("could not reach Ollama") }
        }

        await firstLaunch.processPending(using: crashingProvider, embeddingModel: Self.model)

        // Five attempts on the second batch, backing off 2, 4, 8, 16 seconds.
        #expect(await crashingProvider.log.batchSizes == [32, 32, 32, 32, 32, 32])
        #expect(await delays.delays == [.seconds(2), .seconds(4), .seconds(8), .seconds(16)])
        let failedJob = try #require(try await fixture.embeddingJobs(sourceID).first)
        #expect(failedJob.state == .failed)
        // The first batch was stored before the failure and survives it.
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 32, liveChunkCount: 70))

        // The same process leaves the failed source alone until its cooldown ends.
        let healthyProvider = ScriptedEmbeddingProvider()
        await firstLaunch.processPending(using: healthyProvider, embeddingModel: Self.model)
        #expect(await healthyProvider.log.batchSizes.isEmpty)
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.failed])

        // A relaunch runs the backfill: the failed job is re-opened and only
        // the chunks that are still missing are embedded.
        let nextLaunch = IndexingJobCoordinator(database: fixture.database)
        await nextLaunch.processPending(using: healthyProvider, embeddingModel: Self.model)

        #expect(await healthyProvider.log.batchSizes == [32, 6])
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.completed])
    }

    @Test(.timeLimit(.minutes(1)))
    func failedSourceIsRetriedInTheSameProcessOnceItsCooldownEnds() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 10)
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.maximumEmbeddingAttempts = 2
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: configuration,
            sleep: { _ in },
            now: { clock.withLock { $0 } }
        )
        let unreachable = ScriptedEmbeddingProvider { _, _ in
            throw OllamaClientError.connection("could not reach Ollama")
        }
        await coordinator.processPending(using: unreachable, embeddingModel: Self.model)
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.failed])

        let healthy = ScriptedEmbeddingProvider()
        clock.withLock { $0 = $0.addingTimeInterval(239) }
        await coordinator.processPending(using: healthy, embeddingModel: Self.model)
        #expect(await healthy.log.batchSizes.isEmpty)

        clock.withLock { $0 = $0.addingTimeInterval(2) }
        await coordinator.processPending(using: healthy, embeddingModel: Self.model)
        #expect(await healthy.log.batchSizes == [10])
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.completed])
    }

    @Test(.timeLimit(.minutes(1)))
    func resyncThatReplacesChunksIsReembeddedByTheBackfill() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 5)
        let coordinator = IndexingJobCoordinator(database: fixture.database)
        let provider = ScriptedEmbeddingProvider()
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)

        // Nothing missing: the pass is one count, no embed request, no new job.
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(await provider.log.batchSizes == [5])
        #expect(try await fixture.embeddingJobs(sourceID).count == 1)

        // A re-sync replaces the document: its chunks get new IDs and the old
        // vectors are deleted with the old chunks. No job is enqueued here.
        try await fixture.replaceChunks(of: sourceID, chunkCount: 7)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 7))

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(await provider.log.batchSizes == [5, 7])
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 7, liveChunkCount: 7))
        #expect(try await fixture.embeddingJobs(sourceID).allSatisfy { $0.state == .completed })
    }

    @Test(.timeLimit(.minutes(1)))
    func vectorsWithAStaleIndexIdentifierAreReembedded() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 6)
        let coordinator = IndexingJobCoordinator(database: fixture.database)
        let provider = ScriptedEmbeddingProvider()
        await coordinator.processPending(using: provider, embeddingModel: "old-embed")
        #expect(try await fixture.coverage(sourceID, model: "old-embed")?.missingChunkCount == 0)
        #expect(try await fixture.coverage(sourceID, model: "new-embed")?.embeddedChunkCount == 0)

        await coordinator.processPending(using: provider, embeddingModel: "new-embed")

        #expect(await provider.log.batchSizes == [6, 6])
        #expect(try await fixture.coverage(sourceID, model: "new-embed")?.missingChunkCount == 0)
        #expect(try await fixture.coverage(sourceID, model: "old-embed")?.embeddedChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func concurrentPassesForSeveralSourcesShareOneSerialDrain() async throws {
        let fixture = try EmbeddingFixture()
        var sourceIDs: [UUID] = []
        for _ in 0..<4 {
            sourceIDs.append(try await fixture.seedSource(chunkCount: 40))
        }
        let coordinator = IndexingJobCoordinator(database: fixture.database)
        let provider = ScriptedEmbeddingProvider { _, _ in
            try await Task.sleep(for: .milliseconds(3))
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    await coordinator.processPending(using: provider, embeddingModel: Self.model)
                }
            }
        }
        await coordinator.waitUntilIdle()

        #expect(await provider.log.maximumInFlight == 1)
        #expect(await provider.log.batchSizes.allSatisfy { $0 <= 32 })
        #expect(await provider.log.batchSizes.reduce(0, +) == 160)
        for sourceID in sourceIDs {
            #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func oneBatchTheModelKeepsRejectingDoesNotStarveTheRest() async throws {
        let fixture = try EmbeddingFixture()
        let poisonedSourceID = try await fixture.seedSource(chunkCount: 80, poisonedChunkIndex: 17)
        let healthySourceID = try await fixture.seedSource(chunkCount: 10)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in }
        )
        let provider = ScriptedEmbeddingProvider { _, input in
            if input.contains(where: { $0.contains(EmbeddingFixture.poisonMarker) }) {
                throw OllamaClientError.server(status: 500, message: "runner process no longer running")
            }
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        let coverage = try #require(try await fixture.coverage(poisonedSourceID))
        #expect(coverage.liveChunkCount == 80)
        #expect(coverage.embeddedChunkCount >= 48)
        #expect(coverage.embeddedChunkCount < 80)
        #expect(try await fixture.embeddingJobs(poisonedSourceID).map(\.state) == [.failed])
        // The failure was specific to one batch, so other sources still embed.
        #expect(try await fixture.coverage(healthySourceID)?.missingChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func missingModelFailsWithoutRetriesAndStopsThePass() async throws {
        let fixture = try EmbeddingFixture()
        let firstSourceID = try await fixture.seedSource(chunkCount: 3)
        let secondSourceID = try await fixture.seedSource(chunkCount: 3)
        let delays = DelayLog()
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { await delays.record($0) }
        )
        let provider = ScriptedEmbeddingProvider { _, _ in
            throw OllamaClientError.server(status: 404, message: "model \"test-embed\" not found")
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(await provider.log.batchSizes == [3])
        #expect(await delays.delays.isEmpty)
        let states = try await fixture.embeddingJobs(firstSourceID).map(\.state)
            + fixture.embeddingJobs(secondSourceID).map(\.state)
        #expect(states.sorted { $0.rawValue < $1.rawValue } == [.failed, .pending])
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationLeavesTheJobOpenInsteadOfFailingIt() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 40)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in throw CancellationError() }
        )
        let provider = ScriptedEmbeddingProvider { call, _ in
            if call == 2 { throw OllamaClientError.connection("connection reset by peer") }
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.pending])
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 32, liveChunkCount: 40))

        let resumed = IndexingJobCoordinator(database: fixture.database)
        await resumed.processPending(using: ScriptedEmbeddingProvider(), embeddingModel: Self.model)
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.completed])
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func chunkRemovedWhileItsBatchWasEmbeddingIsSkippedNotFailed() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 4)
        let items = try await fixture.database.chunksMissingEmbedding(
            sourceID: sourceID,
            indexIdentifier: Self.model,
            limit: 10
        )
        try await fixture.database.remove(chunkID: items[0].chunkID)

        let stored = try await fixture.database.saveEmbeddings(items.map {
            StoredEmbedding(
                chunkID: $0.chunkID,
                vector: [0.6, 0.8],
                indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: Self.model)
            )
        })

        #expect(stored == 3)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 3, liveChunkCount: 3))
    }
}

/// The wiring that keeps coverage from eroding: source health reports it, and
/// every path that commits a generation is followed by an indexing pass.
struct EmbeddingCoverageWiringTests {
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func sourceHealthReportsEmbeddingCoverageCounts() async throws {
        let fixture = try await StoreFixture()
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(3)
        _ = try await fixture.coordinator.sync(id: record.id)

        let before = await fixture.repository.sourceHealth(embeddingModel: "test-embed")
        #expect(before[record.id]?.embeddingCoverage == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 3))
        // The committed, verified health row is unaffected by coverage.
        #expect(await fixture.repository.sourceHealth()[record.id]?.embeddingCoverage == nil)

        await fixture.coordinator.processQueuedIndexing(using: ScriptedEmbeddingProvider(), embeddingModel: "test-embed")

        let after = await fixture.repository.sourceHealth(embeddingModel: "test-embed")
        #expect(after[record.id]?.embeddingCoverage == EmbeddingCoverage(embeddedChunkCount: 3, liveChunkCount: 3))
        #expect(after[record.id]?.embeddingCoverage?.isComplete == true)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func launchBackfillsChunksThatEarlierRunsLeftWithoutVectors() async throws {
        let fixture = try await StoreFixture()
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(4)
        // An earlier run committed the source but its embedding job failed.
        _ = try await fixture.coordinator.sync(id: record.id)
        for var job in try await fixture.database.indexingJobs(sourceID: record.id) where job.kind == .embedding {
            job.state = .failed
            job.attempts = 1
            try await fixture.database.save(job: job)
        }

        let store = fixture.makeStore()
        await store.startAutomaticRefreshAndWait()
        try await fixture.waitForCompleteCoverage(in: store, sourceID: record.id, expectedChunks: 4)
        await store.stopAutomaticRefreshAndWait()

        let embeddingJobs = try await fixture.database.indexingJobs(sourceID: record.id).filter { $0.kind == .embedding }
        #expect(embeddingJobs.map(\.state) == [.completed])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func manualSyncIsFollowedByAnIndexingPass() async throws {
        let fixture = try await StoreFixture()
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(2)
        let store = fixture.makeStore()
        await store.reload()

        store.sync(record)
        try await fixture.waitForCompleteCoverage(in: store, sourceID: record.id, expectedChunks: 2)

        // The next sync changes every note, which replaces their chunks.
        await fixture.connector.setNoteCount(5, revision: "edited")
        store.sync(record)
        try await fixture.waitForCompleteCoverage(in: store, sourceID: record.id, expectedChunks: 5)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func scheduledRefreshIsFollowedByAnIndexingPass() async throws {
        let fixture = try await StoreFixture()
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(2)
        _ = try await fixture.coordinator.sync(id: record.id)
        let store = fixture.makeStore()
        await store.reload()

        // The five-minute scheduler loop reaches the store only through its
        // refresh events, so deliver the event a completed refresh produces.
        await store.handleRefreshEvent(.succeeded(record.id, 2))
        try await fixture.waitForCompleteCoverage(in: store, sourceID: record.id, expectedChunks: 2)
    }
}

struct EmbeddingIndexMigrationTests {
    @Test
    func migrationFourteenAddsTheBackfillIndexes() async throws {
        let fixture = try EmbeddingFixture()
        try await fixture.database.migrate()

        #expect(await fixture.database.schemaVersion >= 14)
        let output = try runProcess(
            "/usr/bin/sqlite3",
            ["-readonly", fixture.databaseURL.path, "SELECT name FROM sqlite_master WHERE type = 'index' ORDER BY name;"]
        )
        #expect(output.contains("embeddings_identifier_chunk_index"))
        #expect(output.contains("chunks_live_source_index"))
        #expect(output.contains("documents_deleted_index"))
    }
}

struct IndexDiagnosticsScriptTests {
    @Test(.timeLimit(.minutes(1)))
    func diagnosticsPrintCountsAndNeverContent() async throws {
        let fixture = try EmbeddingFixture()
        let embeddedSourceID = try await fixture.seedSource(chunkCount: 5)
        _ = try await fixture.seedSource(chunkCount: 7)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in }
        )
        // First source embeds, then Ollama becomes unreachable for the second.
        let provider = ScriptedEmbeddingProvider { call, _ in
            if call > 1 { throw OllamaClientError.connection("could not reach Ollama") }
        }
        await coordinator.processPending(using: provider, embeddingModel: "test-embed")
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed")
        let embedded = try #require(try await fixture.database.embeddingCoverage(indexIdentifier: identifier).values.map(\.embeddedChunkCount).max())

        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/index-diagnostics.sh")
        let output = try runProcess(
            "/bin/bash",
            // No --identifier: the script reads the one the pass recorded.
            [script.path, "--db", fixture.databaseURL.path]
        )

        #expect(embedded == 5 || embedded == 7)
        #expect(output.contains("read-only"))
        #expect(!output.contains("temporary backup copy"))
        #expect(output.contains("current index identifier: \(identifier)"))
        #expect(output.contains("ollama unreachable"))
        // Overall coverage: 5 or 7 of the 12 live chunks.
        #expect(output.contains(String(format: "%.1f%%", 100.0 * Double(embedded) / 12.0)))
        // Nothing a user wrote may appear: chunk text, titles, source names, paths.
        #expect(!output.contains(EmbeddingFixture.contentMarker))
        #expect(!output.contains(EmbeddingFixture.titleMarker))
        #expect(!output.contains(EmbeddingFixture.sourceNameMarker))
        #expect(!output.contains(EmbeddingFixture.externalIDMarker))
        #expect(output.contains(String(embeddedSourceID.uuidString.prefix(8))))
        #expect(!output.contains(embeddedSourceID.uuidString))
    }
}

// MARK: - Fixtures

private struct EmbeddingFixture {
    static let poisonMarker = "POISON-CHUNK"
    static let contentMarker = "PRIVATE-BODY-MARKER"
    static let titleMarker = "PRIVATE-TITLE-MARKER"
    static let sourceNameMarker = "PRIVATE-SOURCE-NAME-MARKER"
    static let externalIDMarker = "PRIVATE-PATH-MARKER"

    let databaseURL: URL
    let database: NotchBrainDatabase

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-embedding-backfill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        database = try NotchBrainDatabase(url: databaseURL)
    }

    func seedSource(chunkCount: Int, poisonedChunkIndex: Int? = nil) async throws -> UUID {
        let sourceID = UUID()
        try await database.save(
            source: StoredSource(id: sourceID, kind: "folder", displayName: Self.sourceNameMarker)
        )
        try await replaceChunks(of: sourceID, chunkCount: chunkCount, poisonedChunkIndex: poisonedChunkIndex)
        return sourceID
    }

    /// Replaces the source's single document the way a re-sync of a changed
    /// document does: new chunk rows, with the old chunks and their vectors gone.
    func replaceChunks(of sourceID: UUID, chunkCount: Int, poisonedChunkIndex: Int? = nil) async throws {
        let existing = try await database.documents(sourceID: sourceID).first
        let document = StoredDocument(
            id: existing?.id ?? UUID(),
            sourceID: sourceID,
            externalID: "\(Self.externalIDMarker)/notes.md",
            title: Self.titleMarker,
            text: "\(Self.contentMarker) revision \(UUID().uuidString)",
            sourceLabel: "Fixture"
        )
        let chunks = (0..<chunkCount).map { index in
            let marker = index == poisonedChunkIndex ? Self.poisonMarker : Self.contentMarker
            return StoredChunk(
                documentID: document.id,
                sourceID: sourceID,
                text: "\(marker) passage \(index)",
                startOffset: index,
                endOffset: index + 1
            )
        }
        try await database.replace(document: document, chunks: chunks, embeddings: [])
    }

    func coverage(_ sourceID: UUID, model: String = "test-embed") async throws -> EmbeddingCoverage? {
        try await database.embeddingCoverage(
            indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: model)
        )[sourceID]
    }

    func embeddingJobs(_ sourceID: UUID) async throws -> [IndexingJob] {
        try await database.indexingJobs(sourceID: sourceID).filter { $0.kind == .embedding }
    }
}

@MainActor
private struct StoreFixture {
    let database: NotchBrainDatabase
    let repository: LocalSourceRepository
    let coordinator: LocalSourceCoordinator
    let connector = AdjustableNotesConnector()
    let provider = ScriptedEmbeddingProvider()

    init() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-embedding-wiring-\(UUID().uuidString)", isDirectory: true)
        database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: IndexingJobCoordinator(database: database),
            connectors: [connector]
        )
    }

    func makeStore() -> SourceLibraryStore {
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator, database: database)
        store.configureAutomaticIndexing(using: provider, selectedEmbeddingModel: { "test-embed" })
        return store
    }

    func waitForCompleteCoverage(
        in store: SourceLibraryStore,
        sourceID: UUID,
        expectedChunks: Int
    ) async throws {
        let expected = EmbeddingCoverage(embeddedChunkCount: expectedChunks, liveChunkCount: expectedChunks)
        while store.indexHealthBySourceID[sourceID]?.embeddingCoverage != expected {
            try await Task.sleep(for: .milliseconds(10))
            await store.reload()
        }
    }
}

private actor AdjustableNotesConnector: SourceConnector {
    nonisolated let kind = SourceConnectorKind.appleNotes
    private var noteCount = 0
    private var revision = "initial"

    func setNoteCount(_ count: Int, revision: String = "initial") {
        noteCount = count
        self.revision = revision
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        (0..<noteCount).map { index in
            ConnectorDocument(
                connectorID: record.id,
                externalID: "note-\(index)",
                title: "Note \(index)",
                text: "Synthetic note \(index), \(revision)",
                sourceLabel: "Apple Notes"
            )
        }
    }
}

private actor EmbeddingCallLog {
    private(set) var batchSizes: [Int] = []
    private(set) var maximumInFlight = 0
    private var inFlight = 0

    func begin(batchSize: Int) -> Int {
        batchSizes.append(batchSize)
        inFlight += 1
        maximumInFlight = max(maximumInFlight, inFlight)
        return batchSizes.count
    }

    func end() {
        inFlight -= 1
    }
}

private actor DelayLog {
    private(set) var delays: [Duration] = []

    func record(_ delay: Duration) {
        delays.append(delay)
    }
}

/// An embedding provider whose behaviour per request is scripted. `script`
/// receives the 1-based request number and the batch; throwing fails the request.
private struct ScriptedEmbeddingProvider: InferenceProvider {
    let log = EmbeddingCallLog()
    var script: @Sendable (_ call: Int, _ input: [String]) async throws -> Void = { _, _ in }

    init(script: @escaping @Sendable (_ call: Int, _ input: [String]) async throws -> Void = { _, _ in }) {
        self.script = script
    }

    func status() async -> InferenceProviderStatus { .ready(models: []) }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        let call = await log.begin(batchSize: input.count)
        do {
            try await script(call, input)
        } catch {
            await log.end()
            throw error
        }
        await log.end()
        return input.map { _ in InferenceEmbedding(values: [0.6, 0.8]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private func runProcess(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else {
        throw ProcessFailure(status: process.terminationStatus, output: text)
    }
    return text
}

private struct ProcessFailure: Error, CustomStringConvertible {
    let status: Int32
    let output: String
    var description: String { "exit \(status): \(output)" }
}
