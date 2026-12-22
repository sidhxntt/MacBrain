import Foundation
import Testing
@testable import NotchBrain

/// File fingerprints live in `source_file_fingerprints`, not in the record's
/// JSON, and the revision every question asks for is read from memory.
struct SourceFingerprintStorageTests {
    @Test
    func fingerprintsRoundTripThroughTheirOwnTableAndStayOutOfTheRecordJSON() async throws {
        let fixture = try FingerprintFixture()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let fingerprints = FingerprintFixture.fingerprints(count: 3)
        let record = fixture.record(fingerprints: fingerprints)

        try await database.save(connectorRecord: record)

        #expect(try await database.connectorRecord(id: record.id)?.configuration.fileFingerprints == fingerprints)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM source_file_fingerprints", at: fixture.databaseURL) == 3)
        #expect(try RawSQLite.integer(
            "SELECT instr(CAST(record_json AS TEXT), 'documentExternalIDs') FROM source_records",
            at: fixture.databaseURL
        ) == 0)
        // A file split into several documents keeps all of their identifiers.
        #expect(try RawSQLite.integer(
            "SELECT COUNT(*) FROM source_file_fingerprints WHERE document_external_ids IS NOT NULL",
            at: fixture.databaseURL
        ) == 1)

        // A fresh connection reads exactly what was written, dates included.
        let reopened = try NotchBrainDatabase(url: fixture.databaseURL)
        #expect(try await reopened.connectorRecord(id: record.id)?.configuration.fileFingerprints == fingerprints)

        // A change writes the difference; clearing empties the source's rows.
        var changed = fingerprints
        changed.removeValue(forKey: "/work/b.md")
        changed["/work/d.md"] = FileFingerprint(byteCount: 9, modifiedAt: nil, documentExternalIDs: ["/work/d.md"])
        var updated = record
        updated.configuration.fileFingerprints = changed
        try await reopened.save(connectorRecord: updated)
        #expect(try await NotchBrainDatabase(url: fixture.databaseURL).connectorRecord(id: record.id)?.configuration.fileFingerprints == changed)
        try await reopened.clearFileFingerprints(sourceID: record.id)
        #expect(try await NotchBrainDatabase(url: fixture.databaseURL).connectorRecord(id: record.id)?.configuration.fileFingerprints.isEmpty == true)
    }

    @Test
    func migrationMovesFingerprintsOutOfRecordsWrittenByEarlierBuilds() async throws {
        let fixture = try FingerprintFixture()
        let fingerprints = FingerprintFixture.fingerprints(count: 4)
        let record = fixture.record(fingerprints: fingerprints)
        do {
            let database = try NotchBrainDatabase(url: fixture.databaseURL)
            try await database.save(connectorRecord: record)
        }
        // What schema 23 held: the fingerprints inside the record's JSON and no table.
        try RawSQLite.execute(
            "UPDATE source_records SET record_json = ?",
            binding: try JSONEncoder().encode(record),
            at: fixture.databaseURL
        )
        try RawSQLite.execute("""
            DROP TABLE source_file_fingerprints;
            ALTER TABLE messages DROP COLUMN grounding_chunk_ids;
            DELETE FROM schema_migrations WHERE version >= 24;
            PRAGMA user_version = 23;
            """, at: fixture.databaseURL)

        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()

        #expect(await database.schemaVersion == NotchBrainDatabase.currentSchemaVersion)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM source_file_fingerprints", at: fixture.databaseURL) == 4)
        #expect(try RawSQLite.integer(
            "SELECT instr(CAST(record_json AS TEXT), 'documentExternalIDs') FROM source_records",
            at: fixture.databaseURL
        ) == 0)
        let migrated = try #require(try await database.connectorRecord(id: record.id))
        // Bit-exact dates: a rounded modification date would make every file look changed.
        #expect(migrated.configuration.fileFingerprints == fingerprints)
        #expect(migrated.lastSuccessfulSync == record.lastSuccessfulSync)
        #expect(migrated.displayName == record.displayName)
        #expect(migrated.configuration.localPath == record.configuration.localPath)
    }

    @Test
    func aRecordStillCarryingFingerprintsInItsJSONIsReadWithThem() async throws {
        let fixture = try FingerprintFixture()
        let fingerprints = FingerprintFixture.fingerprints(count: 2)
        let record = fixture.record(fingerprints: fingerprints)
        do {
            let database = try NotchBrainDatabase(url: fixture.databaseURL)
            try await database.save(connectorRecord: record)
        }
        // Written by an older build after the migration ran: JSON only.
        try RawSQLite.execute("DELETE FROM source_file_fingerprints", at: fixture.databaseURL)
        try RawSQLite.execute(
            "UPDATE source_records SET record_json = ?",
            binding: try JSONEncoder().encode(record),
            at: fixture.databaseURL
        )

        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let read = try #require(try await database.connectorRecord(id: record.id))
        #expect(read.configuration.fileFingerprints == fingerprints)
        // Its next save moves them into the table.
        try await database.save(connectorRecord: read)
        #expect(try RawSQLite.integer("SELECT COUNT(*) FROM source_file_fingerprints", at: fixture.databaseURL) == 2)
    }

    @Test(.timeLimit(.minutes(2)))
    func theRevisionAQuestionReadsIsFastWithFiftyThousandFingerprints() async throws {
        let fixture = try FingerprintFixture()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let repository = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        var record = fixture.record(fingerprints: FingerprintFixture.fingerprints(count: 50_000))
        record.status = .ready
        try await repository.save(record)
        _ = try await repository.commitSourceGeneration(
            record: record,
            documents: [ConnectorDocument(
                connectorID: record.id,
                externalID: "/work/0.md",
                title: "0.md",
                text: "REVISION-MARKER",
                sourceLabel: "Folder: Work"
            )]
        )

        let revision = await repository.currentSourceRevision()
        var fastest = Duration.seconds(60)
        for _ in 0..<20 {
            let started = ContinuousClock.now
            #expect(await repository.currentSourceRevision() == revision)
            fastest = min(fastest, ContinuousClock.now - started)
        }
        #expect(fastest < .milliseconds(5))

        // The same revision a repository computes from the database alone.
        let unbootstrapped = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("other.json"),
            database: try NotchBrainDatabase(url: fixture.databaseURL)
        )
        #expect(await unbootstrapped.currentSourceRevision() == revision)

        // And it still moves when what a question may read changes.
        record.status = .paused
        try await repository.save(record)
        #expect(await repository.currentSourceRevision() != revision)
    }
}

private struct FingerprintFixture {
    let directory: URL
    let databaseURL: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "notchbrain-fingerprint-storage-" + UUID().uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("macbrain.sqlite")
    }

    func record(fingerprints: [String: FileFingerprint]) -> ConnectorRecord {
        ConnectorRecord(
            kind: .folder,
            displayName: "Work",
            configuration: .init(localPath: "/work", initialSyncCompleted: true, fileFingerprints: fingerprints),
            status: .ready,
            lastSuccessfulSync: Date(timeIntervalSinceReferenceDate: 800_000_000.123_456_789)
        )
    }

    /// Modification dates with sub-second parts that do not survive rounding.
    static func fingerprints(count: Int) -> [String: FileFingerprint] {
        var fingerprints: [String: FileFingerprint] = [:]
        for index in 0..<count {
            let key = "/work/\(index == 1 ? "b" : String(index)).md"
            fingerprints[key] = FileFingerprint(
                byteCount: Int64(100 + index),
                modifiedAt: Date(timeIntervalSinceReferenceDate: 780_000_000.987_654_321 + Double(index) / 7),
                documentExternalIDs: index == 2 ? ["\(key)#page-1", "\(key)#page-2"] : [key]
            )
        }
        return fingerprints
    }
}
