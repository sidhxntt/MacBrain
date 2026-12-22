import Foundation
import Testing
@testable import NotchBrain

/// A refresh of a file-backed source that finds nothing changed must not
/// re-verify the whole index, and one that finds a change must still commit it.
struct FolderRefreshTests {
    @Test
    func anUnchangedRefreshKeepsTheVerifiedGenerationAndOnlyAdvancesTheSyncTime() async throws {
        let fixture = try FolderRefreshFixture()
        try fixture.write("ALPHA-MARKER launch checklist", to: "plans/launch.md")
        try fixture.write("BETA-MARKER retro notes", to: "plans/retro.md")
        let record = try await fixture.createFolderSource()

        let first = try await fixture.coordinator.sync(id: record.id)
        let firstHealth = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))
        let second = try await fixture.coordinator.sync(id: record.id)
        let secondHealth = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))

        #expect(second.status == .ready)
        #expect(second.documentCount == 2)
        #expect(try #require(second.lastSuccessfulSync) > (try #require(first.lastSuccessfulSync)))
        #expect(secondHealth.lastSuccessfulSync == second.lastSuccessfulSync)
        // The index was not re-verified, and says so.
        #expect(secondHealth.lastVerifiedAt == firstHealth.lastVerifiedAt)
        #expect(secondHealth.documentCount == firstHealth.documentCount)
        #expect(secondHealth.chunkCount == firstHealth.chunkCount)
        #expect(secondHealth.contentRevision == firstHealth.contentRevision)
        #expect(try await fixture.database.searchChunks(matching: "ALPHA-MARKER").count == 1)
        // SQLite stores the time as seconds since 1970, which is not bit-exact with `Date`.
        let persistedHealth = try #require(try await fixture.database.indexHealth(sourceID: record.id))
        let persistedSyncTime = try #require(persistedHealth.lastSuccessfulSync)
        #expect(abs(persistedSyncTime.timeIntervalSince(try #require(second.lastSuccessfulSync))) < 0.001)
        #expect(try await fixture.database.connectorRecord(id: record.id)?.lastSuccessfulSync == second.lastSuccessfulSync)
    }

    @Test
    func aModifiedFileIsCommittedAfterAnUnchangedRefresh() async throws {
        let fixture = try FolderRefreshFixture()
        try fixture.write("ALPHA-MARKER launch checklist", to: "launch.md")
        let record = try await fixture.createFolderSource()
        _ = try await fixture.coordinator.sync(id: record.id)
        _ = try await fixture.coordinator.sync(id: record.id)
        let unchangedHealth = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))

        try fixture.write("GAMMA-MARKER the launch checklist was rewritten", to: "launch.md")
        let refreshed = try await fixture.coordinator.sync(id: record.id)
        let refreshedHealth = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))

        #expect(refreshed.documentCount == 1)
        #expect(refreshedHealth.contentRevision != unchangedHealth.contentRevision)
        #expect(try #require(refreshedHealth.lastVerifiedAt) > (try #require(unchangedHealth.lastVerifiedAt)))
        #expect(try await fixture.database.searchChunks(matching: "GAMMA-MARKER").count == 1)
        #expect(try await fixture.database.searchChunks(matching: "ALPHA-MARKER").isEmpty)
    }

    @Test
    func addedAndRemovedFilesAreCommittedAfterAnUnchangedRefresh() async throws {
        let fixture = try FolderRefreshFixture()
        try fixture.write("ALPHA-MARKER launch checklist", to: "launch.md")
        try fixture.write("BETA-MARKER retro notes", to: "retro.md")
        let record = try await fixture.createFolderSource()
        _ = try await fixture.coordinator.sync(id: record.id)
        _ = try await fixture.coordinator.sync(id: record.id)

        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("retro.md"))
        let afterRemoval = try await fixture.coordinator.sync(id: record.id)
        #expect(afterRemoval.documentCount == 1)
        #expect(try await fixture.database.searchChunks(matching: "BETA-MARKER").isEmpty)

        try fixture.write("DELTA-MARKER roadmap", to: "roadmap.md")
        let afterAddition = try await fixture.coordinator.sync(id: record.id)
        #expect(afterAddition.documentCount == 2)
        #expect(try await fixture.database.searchChunks(matching: "DELTA-MARKER").count == 1)
        #expect(try await fixture.database.searchChunks(matching: "ALPHA-MARKER").count == 1)
    }

    @Test
    func aNewExclusionAfterAnUnchangedRefreshForcesAFullReconcile() async throws {
        let fixture = try FolderRefreshFixture()
        try fixture.write("ALPHA-MARKER launch checklist", to: "plans/launch.md")
        try fixture.write("BETA-MARKER retro notes", to: "archive/retro.md")
        let record = try await fixture.createFolderSource()
        _ = try await fixture.coordinator.sync(id: record.id)
        _ = try await fixture.coordinator.sync(id: record.id)
        let unchangedHealth = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))

        // No file changed on disk; only what the source may index did.
        var excluding = try #require(await fixture.repository.record(id: record.id))
        excluding.configuration.excludedRelativePaths = ["archive"]
        try await fixture.repository.save(excluding)
        let refreshed = try await fixture.coordinator.sync(id: record.id)
        let refreshedHealth = try #require(await fixture.repository.verifiedIndexHealth(for: record.id))

        #expect(refreshed.documentCount == 1)
        #expect(refreshedHealth.documentCount == 1)
        #expect(try #require(refreshedHealth.lastVerifiedAt) > (try #require(unchangedHealth.lastVerifiedAt)))
        #expect(try await fixture.database.searchChunks(matching: "BETA-MARKER").isEmpty)
        #expect(try await fixture.database.searchChunks(matching: "ALPHA-MARKER").count == 1)
        #expect(refreshed.configuration.fileFingerprints.keys.allSatisfy { !$0.contains("/archive/") })
    }

    @Test
    func aSourceWithoutAVerifiedGenerationIsNeverConfirmedAsUnchanged() async throws {
        let fixture = try FolderRefreshFixture()
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Work",
            configuration: .init(localPath: fixture.root.path),
            status: .syncing
        )
        try await fixture.repository.save(record)
        var completed = record
        completed.status = .ready
        completed.lastSuccessfulSync = .now

        let confirmed = try await fixture.repository.confirmUnchangedSourceGeneration(record: completed)

        #expect(confirmed == nil)
        #expect(await fixture.repository.record(id: record.id)?.status == .syncing)
        #expect(await fixture.repository.verifiedIndexHealth(for: record.id) == nil)
    }
}

private struct FolderRefreshFixture {
    let root: URL
    let database: NotchBrainDatabase
    let repository: LocalSourceRepository
    let coordinator: LocalSourceCoordinator

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "notchbrain-folder-refresh-tests-" + UUID().uuidString,
            isDirectory: true
        )
        root = directory.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        self.database = database
        repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        coordinator = LocalSourceCoordinator(repository: repository, connectors: [FolderConnector()])
    }

    func write(_ text: String, to relativePath: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url)
    }

    func createFolderSource() async throws -> ConnectorRecord {
        try await coordinator.create(
            kind: .folder,
            displayName: "Work",
            configuration: .init(localPath: root.path)
        )
    }
}
