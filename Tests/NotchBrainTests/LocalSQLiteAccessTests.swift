import Foundation
import SQLite3
import Testing
@testable import NotchBrain

@Suite("Local SQLite library access")
struct LocalSQLiteAccessTests {
    private let fastOptions: LocalSQLiteAccess.Options

    private let directory: URL

    init() throws {
        directory = try LocalLibraryFixture.temporaryDirectory()
        fastOptions = LocalSQLiteAccess.Options(
            busyTimeoutMilliseconds: 50,
            snapshotParentDirectory: directory.appendingPathComponent("snapshots", isDirectory: true)
        )
    }

    private func snapshotDirectories() -> [String] {
        let contents = try? FileManager.default.contentsOfDirectory(atPath: fastOptions.snapshotParentDirectory.path)
        return (contents ?? []).filter { $0.hasPrefix(LocalSQLiteAccess.snapshotDirectoryPrefix) }
    }

    @Test("An unlocked database is read in place, including NULL and BLOB columns")
    func readsUnlockedDatabaseInPlace() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let fixture = try FixtureSQLiteDatabase(url: url)
        try fixture.execute("""
            CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT, payload BLOB);
            INSERT INTO item VALUES (1, 'first', x'00FF10');
            INSERT INTO item VALUES (2, NULL, NULL);
            """)
        fixture.close()

        let rows = try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { connection in
            try connection.rows("SELECT id, name FROM item ORDER BY id;")
        }
        #expect(rows == [["1", "first"], ["2", ""]])

        let payloads = try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { connection in
            var payloads: [Data?] = []
            try connection.forEachRow("SELECT payload FROM item ORDER BY id;") { row in
                payloads.append(row.data(0))
            }
            return payloads
        }
        #expect(payloads == [Data([0x00, 0xFF, 0x10]), nil])
        #expect(snapshotDirectories().isEmpty)
    }

    @Test("A database its owner holds locked is read from a private copy that is then deleted")
    func readsLockedDatabaseFromPrivateCopy() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("History")
        let owner = try LocalLibraryFixture.makeChromiumHistory(at: url)
        try owner.holdExclusiveLock()
        defer { owner.close() }
        #expect(FixtureSQLiteDatabase.readResultCode(at: url) == SQLITE_BUSY)

        let rows = try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { connection in
            try connection.rows("SELECT url FROM urls;")
        }

        #expect(rows == [["https://fixture.example/history"]])
        #expect(snapshotDirectories().isEmpty)
        // The owner's lock and data are untouched.
        #expect(FixtureSQLiteDatabase.readResultCode(at: url) == SQLITE_BUSY)
        try owner.execute("INSERT INTO urls VALUES (2, 'https://fixture.example/after', 'After', 1, 1);")
    }

    @Test("The private copy includes rows still in the write-ahead log")
    func privateCopyIncludesWriteAheadLog() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("places.sqlite")
        let owner = try FixtureSQLiteDatabase(url: url)
        defer { owner.close() }
        // Exclusive WAL mode keeps other connections out; with automatic
        // checkpoints off, the inserted row exists only in `places.sqlite-wal`.
        try owner.execute("""
            PRAGMA locking_mode = EXCLUSIVE;
            PRAGMA journal_mode = WAL;
            PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT);
            INSERT INTO moz_places VALUES (1, 'https://fixture.example/wal-only');
            """)
        #expect(FileManager.default.fileExists(atPath: url.path + "-wal"))
        #expect(FixtureSQLiteDatabase.readResultCode(at: url) != SQLITE_OK)

        let rows = try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { connection in
            try connection.rows("SELECT url FROM moz_places;")
        }

        #expect(rows == [["https://fixture.example/wal-only"]])
        #expect(snapshotDirectories().isEmpty)
    }

    @Test("A locked database that cannot be copied reports locked, not permission denied")
    func lockedDatabaseWithoutCopyReportsLocked() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("History")
        let owner = try LocalLibraryFixture.makeChromiumHistory(at: url)
        try owner.holdExclusiveLock()
        defer { owner.close() }
        // A regular file where the snapshot directory should go makes the copy impossible.
        let blocker = directory.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)
        let options = LocalSQLiteAccess.Options(
            busyTimeoutMilliseconds: 50,
            snapshotParentDirectory: blocker.appendingPathComponent("child", isDirectory: true)
        )

        #expect(throws: LocalLibraryReadFailure.locked) {
            try LocalSQLiteAccess.withDatabase(at: url, options: options) { connection in
                try connection.rows("SELECT url FROM urls;")
            }
        }
    }

    @Test("Missing, unreadable-by-permission and non-database files are told apart")
    func fileFailuresAreClassified() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let missing = directory.appendingPathComponent("absent.sqlite")
        #expect(throws: LocalLibraryReadFailure.missing) {
            try LocalSQLiteAccess.withDatabase(at: missing, options: fastOptions) { try $0.rows("SELECT 1;") }
        }

        let denied = directory.appendingPathComponent("denied.sqlite")
        try FixtureSQLiteDatabase(url: denied).execute("CREATE TABLE item (id INTEGER);")
        try LocalLibraryFixture.revokeAccess(to: denied)
        #expect(throws: LocalLibraryReadFailure.permissionDenied) {
            try LocalSQLiteAccess.withDatabase(at: denied, options: fastOptions) { try $0.rows("SELECT 1;") }
        }

        let garbage = directory.appendingPathComponent("garbage.sqlite")
        try Data(repeating: 0x41, count: 4_096).write(to: garbage)
        #expect(throws: LocalLibraryReadFailure.unreadable) {
            try LocalSQLiteAccess.withDatabase(at: garbage, options: fastOptions) {
                try $0.rows("SELECT count(*) FROM sqlite_master;")
            }
        }

        #expect(throws: LocalLibraryReadFailure.unreadable) {
            try LocalSQLiteAccess.withDatabase(at: directory, options: fastOptions) { try $0.rows("SELECT 1;") }
        }

        let wrongSchema = directory.appendingPathComponent("schema.sqlite")
        try FixtureSQLiteDatabase(url: wrongSchema).execute("CREATE TABLE other (id INTEGER);")
        #expect(throws: LocalLibraryReadFailure.unreadable) {
            try LocalSQLiteAccess.withDatabase(at: wrongSchema, options: fastOptions) {
                try $0.rows("SELECT url FROM urls;")
            }
        }
        #expect(snapshotDirectories().isEmpty)
    }

    @Test(
        "SQLite result codes map locked and busy apart from permission denial",
        arguments: [
            (LocalSQLiteStatus(resultCode: SQLITE_BUSY), LocalLibraryReadFailure.locked, true),
            (LocalSQLiteStatus(resultCode: SQLITE_BUSY | (2 << 8)), .locked, true),
            (LocalSQLiteStatus(resultCode: SQLITE_LOCKED), .locked, true),
            (LocalSQLiteStatus(resultCode: SQLITE_AUTH, message: "authorization denied"), .permissionDenied, false),
            (LocalSQLiteStatus(resultCode: SQLITE_PERM), .permissionDenied, false),
            (LocalSQLiteStatus(resultCode: SQLITE_CANTOPEN, systemErrno: EPERM), .permissionDenied, false),
            (LocalSQLiteStatus(resultCode: SQLITE_CANTOPEN, systemErrno: EACCES), .permissionDenied, false),
            (LocalSQLiteStatus(resultCode: SQLITE_CANTOPEN, systemErrno: ENOENT), .missing, false),
            // The file itself was readable, so this is an unreadable -shm or journal: worth a copy, not an FDA prompt.
            (LocalSQLiteStatus(resultCode: SQLITE_CANTOPEN, message: "unable to open database file"), .unreadable, true),
            (LocalSQLiteStatus(resultCode: SQLITE_READONLY), .unreadable, true),
            (LocalSQLiteStatus(resultCode: SQLITE_NOTADB), .unreadable, false),
            (LocalSQLiteStatus(resultCode: SQLITE_ERROR, message: "no such table: urls"), .unreadable, false),
        ]
    )
    func resultCodesAreClassified(
        status: LocalSQLiteStatus,
        failure: LocalLibraryReadFailure,
        warrantsSnapshot: Bool
    ) {
        #expect(status.failure == failure)
        #expect(status.warrantsSnapshot == warrantsSnapshot)
    }

    @Test("Locked, denied, missing and unreadable libraries produce distinct connector errors")
    func connectorErrorsAreDistinct() {
        let source = "Chrome history"
        #expect(
            LocalLibraryReadFailure.permissionDenied.connectorError(source: source)
                == .permissionDenied("NotchBrain needs Full Disk Access to read Chrome history. Enable it in System Settings, then reauthorize.")
        )
        #expect(
            LocalLibraryReadFailure.locked.connectorError(source: source)
                == .sourceUnavailable("Chrome history is locked by another app and could not be read. Quit that app, then sync again.")
        )
        #expect(
            LocalLibraryReadFailure.missing.connectorError(source: source)
                == .sourceUnavailable("Chrome history was not found on this Mac.")
        )
        #expect(
            LocalLibraryReadFailure.unreadable.connectorError(source: "this local library")
                == .sourceUnavailable("This local library could not be read.")
        )
        // Text-only classification no longer treats every failed open as a missing permission.
        #expect(
            LocalSQLiteReader.connectorError(for: "database is locked")
                == .sourceUnavailable("This local library is locked by another app and could not be read. Quit that app, then sync again.")
        )
        #expect(
            LocalSQLiteReader.connectorError(for: "unable to open database file")
                == .sourceUnavailable("This local library could not be read.")
        )
    }

    @Test("The reader runs several queries against one copy and names the source in errors")
    func readerRunsQueriesAndNamesSource() async throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("History")
        let owner = try LocalLibraryFixture.makeChromiumHistory(at: url)
        try owner.holdExclusiveLock()
        defer { owner.close() }
        let reader = LocalSQLiteReader(options: fastOptions)

        let outputs = try await reader.read(
            databaseURL: url,
            queries: ["SELECT id, url FROM urls;", "SELECT id, tab_url FROM downloads;", "SELECT 1 WHERE 0;"],
            sourceName: "Chrome history"
        )
        #expect(outputs == [
            "1\u{1F}https://fixture.example/history\n",
            "1\u{1F}https://fixture.example/file.zip\n",
            "",
        ])
        #expect(snapshotDirectories().isEmpty)

        let denied = directory.appendingPathComponent("denied.sqlite")
        try FixtureSQLiteDatabase(url: denied).execute("CREATE TABLE item (id INTEGER);")
        try LocalLibraryFixture.revokeAccess(to: denied)
        await #expect(throws: ConnectorError.permissionDenied(
            "NotchBrain needs Full Disk Access to read Chrome history. Enable it in System Settings, then reauthorize."
        )) {
            _ = try await reader.read(databaseURL: denied, queries: ["SELECT 1;"], sourceName: "Chrome history")
        }
        await #expect(throws: ConnectorError.permissionDenied(
            "NotchBrain needs Full Disk Access to read this local library. Enable it in System Settings, then reauthorize."
        )) {
            _ = try await reader.read(databaseURL: denied, query: "SELECT 1;")
        }
        // Connectors hold the reader as an existential; the source name must survive that dispatch too.
        let erased: any LocalSQLiteReading = reader
        await #expect(throws: ConnectorError.permissionDenied(
            "NotchBrain needs Full Disk Access to read Safari history. Enable it in System Settings, then reauthorize."
        )) {
            _ = try await erased.read(databaseURL: denied, queries: ["SELECT 1;"], sourceName: "Safari history")
        }
    }

    @Test("Copies abandoned by an interrupted read are removed on the next locked read")
    func staleSnapshotsAreRemoved() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fileManager = FileManager.default
        let parent = fastOptions.snapshotParentDirectory
        let stale = parent.appendingPathComponent(LocalSQLiteAccess.snapshotDirectoryPrefix + "stale", isDirectory: true)
        let recent = parent.appendingPathComponent(LocalSQLiteAccess.snapshotDirectoryPrefix + "recent", isDirectory: true)
        let unrelated = parent.appendingPathComponent("unrelated", isDirectory: true)
        for url in [stale, recent, unrelated] {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let twoHoursAgo = Date.now.addingTimeInterval(-7_200)
        try fileManager.setAttributes([.creationDate: twoHoursAgo], ofItemAtPath: stale.path)
        try fileManager.setAttributes([.creationDate: twoHoursAgo], ofItemAtPath: unrelated.path)

        let url = directory.appendingPathComponent("History")
        let owner = try LocalLibraryFixture.makeChromiumHistory(at: url)
        try owner.holdExclusiveLock()
        defer { owner.close() }
        _ = try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { try $0.rows("SELECT 1;") }

        #expect(!fileManager.fileExists(atPath: stale.path))
        #expect(fileManager.fileExists(atPath: recent.path))
        #expect(fileManager.fileExists(atPath: unrelated.path))
    }

    @Test("A file hidden by a folder the app may not enter is denied, not missing")
    func presenceDistinguishesDeniedFromMissing() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let folder = directory.appendingPathComponent("protected", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("library.sqlite")
        try Data("x".utf8).write(to: file)

        #expect(LocalLibraryFile.presence(of: file) == .present)
        #expect(LocalLibraryFile.presence(of: folder.appendingPathComponent("absent")) == .missing)
        #expect(LocalLibraryFile.presence(of: folder.appendingPathComponent("absent/deeper/file")) == .missing)

        try LocalLibraryFixture.revokeAccess(to: folder)
        #expect(LocalLibraryFile.presence(of: file) == .permissionDenied)
        #expect(LocalLibraryFile.presence(of: folder.appendingPathComponent("absent")) == .permissionDenied)
        #expect(throws: LocalLibraryReadFailure.permissionDenied) {
            try LocalLibraryFile.entryNames(inDirectory: folder)
        }
    }
}
