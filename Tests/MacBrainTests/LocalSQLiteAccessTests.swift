import Foundation
import SQLite3
import Testing
@testable import MacBrain

@Suite("Local SQLite library access")
struct LocalSQLiteAccessTests {
    /// Short busy timeout, with the private copy of a locked database enabled.
    private let fastOptions: LocalSQLiteAccess.Options
    /// The same, with the default of never copying.
    private let noCopyOptions: LocalSQLiteAccess.Options

    private let directory: URL

    init() throws {
        directory = try LocalLibraryFixture.temporaryDirectory()
        let snapshots = directory.appendingPathComponent("snapshots", isDirectory: true)
        fastOptions = LocalSQLiteAccess.Options(
            busyTimeoutMilliseconds: 50,
            snapshotParentDirectory: snapshots,
            copyFallback: true
        )
        noCopyOptions = LocalSQLiteAccess.Options(busyTimeoutMilliseconds: 50, snapshotParentDirectory: snapshots)
    }

    private func snapshotDirectory(named suffix: String) throws -> URL {
        let url = fastOptions.snapshotParentDirectory
            .appendingPathComponent(LocalSQLiteAccess.snapshotDirectoryPrefix + suffix, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("leftover".utf8).write(to: url.appendingPathComponent("snapshot.sqlite"))
        return url
    }

    private func posixMode(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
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
            snapshotParentDirectory: blocker.appendingPathComponent("child", isDirectory: true),
            copyFallback: true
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
            // The database file exists by the time SQLite is asked, so ENOENT is a companion file: worth a copy.
            (LocalSQLiteStatus(resultCode: SQLITE_CANTOPEN, systemErrno: ENOENT), .missing, true),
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
                == .permissionDenied("MacBrain needs Full Disk Access to read Chrome history. Enable it in System Settings, then reauthorize.")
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
            "MacBrain needs Full Disk Access to read Chrome history. Enable it in System Settings, then reauthorize."
        )) {
            _ = try await reader.read(databaseURL: denied, queries: ["SELECT 1;"], sourceName: "Chrome history")
        }
        await #expect(throws: ConnectorError.permissionDenied(
            "MacBrain needs Full Disk Access to read this local library. Enable it in System Settings, then reauthorize."
        )) {
            _ = try await reader.read(databaseURL: denied, query: "SELECT 1;")
        }
        // Connectors hold the reader as an existential; the source name must survive that dispatch too.
        let erased: any LocalSQLiteReading = reader
        await #expect(throws: ConnectorError.permissionDenied(
            "MacBrain needs Full Disk Access to read Safari history. Enable it in System Settings, then reauthorize."
        )) {
            _ = try await erased.read(databaseURL: denied, queries: ["SELECT 1;"], sourceName: "Safari history")
        }
    }

    @Test("By default a locked database is reported as locked and never copied")
    func copyFallbackIsOptIn() throws {
        defer { LocalLibraryFixture.remove(directory) }
        #expect(LocalSQLiteAccess.Options().copyFallback == false)
        #expect(BrowserDatabaseReader.defaultOptions.copyFallback)

        let url = directory.appendingPathComponent("chat.db")
        let owner = try LocalLibraryFixture.makeChromiumHistory(at: url)
        try owner.holdExclusiveLock()
        defer { owner.close() }

        var bodyRuns = 0
        #expect(throws: LocalLibraryReadFailure.locked) {
            try LocalSQLiteAccess.withDatabase(at: url, options: noCopyOptions) { connection in
                bodyRuns += 1
                return try connection.rows("SELECT url FROM urls;")
            }
        }
        #expect(bodyRuns == 1, "The body only ever saw the live database")
        #expect(snapshotDirectories().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: noCopyOptions.snapshotParentDirectory.path))
    }

    @Test("The private copy is readable by this user only and its directory names this process")
    func privateCopyIsOwnerOnly() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("places.sqlite")
        let owner = try FixtureSQLiteDatabase(url: url)
        defer { owner.close() }
        try owner.execute("""
            PRAGMA locking_mode = EXCLUSIVE;
            PRAGMA journal_mode = WAL;
            PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT);
            INSERT INTO moz_places VALUES (1, 'https://fixture.example/wal-only');
            """)
        // World-readable originals must not make world-readable copies.
        for suffix in ["", "-wal"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path + suffix)
        }

        var directoryModes: [Int] = []
        var fileModes: [String: Int] = [:]
        var directoryNames: [String] = []
        _ = try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { connection in
            let rows = try connection.rows("SELECT url FROM moz_places;")
            // Only reached on the copy: the live database is locked.
            for name in snapshotDirectories() {
                let snapshot = fastOptions.snapshotParentDirectory.appendingPathComponent(name)
                directoryNames.append(name)
                directoryModes.append(try posixMode(of: snapshot))
                for file in try FileManager.default.contentsOfDirectory(atPath: snapshot.path) {
                    fileModes[file] = try posixMode(of: snapshot.appendingPathComponent(file))
                }
            }
            return rows
        }

        #expect(directoryModes == [0o700])
        #expect(directoryNames.count == 1)
        #expect(directoryNames.first?.hasPrefix("\(LocalSQLiteAccess.snapshotDirectoryPrefix)\(getpid())-") == true)
        #expect(fileModes["snapshot.sqlite"] == 0o600)
        #expect(fileModes["snapshot.sqlite-wal"] == 0o600)
        #expect(fileModes.values.allSatisfy { $0 == 0o600 })
        #expect(snapshotDirectories().isEmpty)
    }

    @Test("The private copy is deleted when the read of it fails")
    func privateCopyIsDeletedWhenTheBodyThrows() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("History")
        let owner = try LocalLibraryFixture.makeChromiumHistory(at: url)
        try owner.holdExclusiveLock()
        defer { owner.close() }

        struct BodyFailure: Error {}
        var copiesSeenByBody = 0
        #expect(throws: BodyFailure.self) {
            try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { connection in
                _ = try connection.rows("SELECT url FROM urls;")
                copiesSeenByBody += snapshotDirectories().count
                throw BodyFailure()
            }
        }
        #expect(copiesSeenByBody == 1, "The body threw while the copy existed")
        #expect(snapshotDirectories().isEmpty)

        // A SQLite failure against the copy is cleaned up the same way.
        #expect(throws: LocalLibraryReadFailure.unreadable) {
            try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { connection in
                _ = try connection.rows("SELECT url FROM urls;")
                return try connection.rows("SELECT missing_column FROM urls;")
            }
        }
        #expect(snapshotDirectories().isEmpty)
    }

    @Test("Copies left by another process are removed on first use, even when nothing is locked")
    func abandonedSnapshotsAreRemovedOnFirstUse() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fileManager = FileManager.default
        // No process has an ID this large, so its copy was abandoned moments ago by a run that died.
        let deadProcess = try snapshotDirectory(named: "2147483646-\(UUID().uuidString)")
        let unknownOwner = try snapshotDirectory(named: UUID().uuidString)
        // The parent of the test process is running: a second instance in the middle of a read.
        let runningProcess = try snapshotDirectory(named: "\(getppid())-\(UUID().uuidString)")
        let runningProcessLongAgo = try snapshotDirectory(named: "\(getppid())-\(UUID().uuidString)")
        try fileManager.setAttributes(
            [.creationDate: Date.now.addingTimeInterval(-7_200)], ofItemAtPath: runningProcessLongAgo.path)
        let ownCopy = try snapshotDirectory(named: "\(getpid())-\(UUID().uuidString)")
        let unrelated = fastOptions.snapshotParentDirectory.appendingPathComponent("unrelated", isDirectory: true)
        try fileManager.createDirectory(at: unrelated, withIntermediateDirectories: true)

        // An ordinary read of an unlocked database, with copying off.
        let url = directory.appendingPathComponent("library.sqlite")
        try FixtureSQLiteDatabase(url: url).execute("CREATE TABLE item (id INTEGER);")
        _ = try LocalSQLiteAccess.withDatabase(at: url, options: noCopyOptions) { try $0.rows("SELECT 1;") }

        #expect(!fileManager.fileExists(atPath: deadProcess.path))
        #expect(!fileManager.fileExists(atPath: unknownOwner.path))
        #expect(!fileManager.fileExists(atPath: runningProcessLongAgo.path))
        #expect(fileManager.fileExists(atPath: runningProcess.path))
        #expect(fileManager.fileExists(atPath: ownCopy.path))
        #expect(fileManager.fileExists(atPath: unrelated.path))

        // A copy was kept because its process looked alive, so the directory is
        // examined again on the next read instead of waiting for a relaunch.
        let diedSince = try snapshotDirectory(named: "2147483646-\(UUID().uuidString)")
        _ = try LocalSQLiteAccess.withDatabase(at: url, options: noCopyOptions) { try $0.rows("SELECT 1;") }
        #expect(!fileManager.fileExists(atPath: diedSince.path))
        #expect(fileManager.fileExists(atPath: runningProcess.path))
        #expect(LocalSQLiteAccess.removeAbandonedSnapshots(in: fastOptions.snapshotParentDirectory), "A live copy remains")

        // Once a sweep leaves no other process's copy behind, reads stop rescanning.
        try fileManager.removeItem(at: runningProcess)
        _ = try LocalSQLiteAccess.withDatabase(at: url, options: noCopyOptions) { try $0.rows("SELECT 1;") }
        let afterCleanSweep = try snapshotDirectory(named: "2147483646-\(UUID().uuidString)")
        _ = try LocalSQLiteAccess.withDatabase(at: url, options: noCopyOptions) { try $0.rows("SELECT 1;") }
        #expect(fileManager.fileExists(atPath: afterCleanSweep.path))
        // The launch-time sweep is unconditional.
        #expect(!LocalSQLiteAccess.removeAbandonedSnapshots(in: fastOptions.snapshotParentDirectory))
        #expect(!fileManager.fileExists(atPath: afterCleanSweep.path))
        #expect(fileManager.fileExists(atPath: ownCopy.path))
    }

    @Test("Copies left under the product's old name are swept like current ones")
    func legacySnapshotsAreRemoved() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let fileManager = FileManager.default
        let parent = fastOptions.snapshotParentDirectory
        func legacyCopy(_ suffix: String) throws -> URL {
            let url = parent.appendingPathComponent(
                LocalSQLiteAccess.legacySnapshotDirectoryPrefix + suffix, isDirectory: true)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let deadProcess = try legacyCopy("2147483646-\(UUID().uuidString)")
        let runningProcess = try legacyCopy("\(getppid())-\(UUID().uuidString)")
        let unrelated = parent.appendingPathComponent("NotchBrain-other", isDirectory: true)
        try fileManager.createDirectory(at: unrelated, withIntermediateDirectories: true)

        #expect(LocalSQLiteAccess.removeAbandonedSnapshots(in: parent), "A live copy remains")
        #expect(!fileManager.fileExists(atPath: deadProcess.path))
        #expect(fileManager.fileExists(atPath: runningProcess.path))
        #expect(fileManager.fileExists(atPath: unrelated.path))
    }

    @Test("A copy that fails on a companion file or the destination is not blamed on Full Disk Access")
    func copyFailuresAreNotPermissionDenials() throws {
        defer { LocalLibraryFixture.remove(directory) }
        let url = directory.appendingPathComponent("History")
        let owner = try LocalLibraryFixture.makeChromiumHistory(at: url)
        try owner.holdExclusiveLock()
        defer { owner.close() }

        // The destination cannot be written.
        let readOnlyParent = directory.appendingPathComponent("read-only", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyParent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnlyParent.path)
        let unwritable = LocalSQLiteAccess.Options(
            busyTimeoutMilliseconds: 50, snapshotParentDirectory: readOnlyParent, copyFallback: true)
        #expect(throws: LocalLibraryReadFailure.locked) {
            try LocalSQLiteAccess.withDatabase(at: url, options: unwritable) { try $0.rows("SELECT url FROM urls;") }
        }

        // The database is readable but a companion file is not.
        let companion = URL(fileURLWithPath: url.path + "-wal")
        try Data("not a write-ahead log".utf8).write(to: companion)
        try LocalLibraryFixture.revokeAccess(to: companion)
        #expect(throws: LocalLibraryReadFailure.locked) {
            try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { try $0.rows("SELECT url FROM urls;") }
        }
        #expect(snapshotDirectories().isEmpty)

        // A refused write is never classified as a missing read permission.
        let refusedWrite = CocoaError(.fileWriteNoPermission, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)),
        ])
        #expect(LocalLibraryReadFailure(fileError: refusedWrite) == .unreadable)
        let refusedRead = CocoaError(.fileReadNoPermission, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)),
        ])
        #expect(LocalLibraryReadFailure(fileError: refusedRead) == .permissionDenied)
    }

    @Test("A database whose journal files cannot be created in place is read from a copy, not reported missing")
    func unopenableCompanionFilesFallBackToCopy() throws {
        defer { LocalLibraryFixture.remove(directory) }
        // A write-ahead-log database in a folder that cannot be written: a
        // read-only connection can neither find nor create its `-shm` file.
        let folder = directory.appendingPathComponent("read-only-library", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("History.db")
        let owner = try FixtureSQLiteDatabase(url: url)
        try owner.execute("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT);
            INSERT INTO history_items VALUES (1, 'https://fixture.example/wal');
            PRAGMA wal_checkpoint(TRUNCATE);
            """)
        owner.close()
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        #expect(FixtureSQLiteDatabase.readResultCode(at: url, query: "SELECT url FROM history_items;") == SQLITE_CANTOPEN)

        let rows = try LocalSQLiteAccess.withDatabase(at: url, options: fastOptions) { connection in
            try connection.rows("SELECT url FROM history_items;")
        }
        #expect(rows == [["https://fixture.example/wal"]])
        #expect(snapshotDirectories().isEmpty)

        // Without the copy the file is reported as unreadable; it is not missing.
        #expect(throws: LocalLibraryReadFailure.unreadable) {
            try LocalSQLiteAccess.withDatabase(at: url, options: noCopyOptions) { connection in
                try connection.rows("SELECT url FROM history_items;")
            }
        }

        // SQLite's "no such file" about a database that exists is a journal file, not a missing library.
        let noSuchFile = LocalSQLiteStatus(resultCode: SQLITE_CANTOPEN, systemErrno: ENOENT)
        #expect(noSuchFile.warrantsSnapshot)
        #expect(LocalSQLiteAccess.liveFailure(for: noSuchFile, databaseExists: true) == .unreadable)
        #expect(LocalSQLiteAccess.liveFailure(for: noSuchFile, databaseExists: false) == .missing)
        #expect(LocalSQLiteAccess.liveFailure(for: LocalSQLiteStatus(resultCode: SQLITE_BUSY), databaseExists: true) == .locked)
    }

    @Test("Failure diagnostics carry result codes and a file name, never a path or SQLite's message")
    func diagnosticsCarryCodesOnly() {
        let status = LocalSQLiteStatus(
            resultCode: SQLITE_IOERR | (10 << 8),
            systemErrno: EIO,
            message: "disk I/O error near secret_table"
        )
        let databaseURL = URL(fileURLWithPath: "/Users/someone/Library/Safari/History.db")

        let diagnostic = status.diagnostic(file: databaseURL.lastPathComponent, stage: "live")

        #expect(diagnostic == "file=History.db stage=live sqlite=10 extended=2570 errno=5")
        #expect(!diagnostic.contains("someone"))
        #expect(!diagnostic.contains("secret_table"))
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
