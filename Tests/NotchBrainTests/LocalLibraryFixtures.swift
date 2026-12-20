import Foundation
import SQLite3

/// A writable SQLite connection for building synthetic library databases and
/// for holding them locked the way a running browser does.
final class FixtureSQLiteDatabase {
    private var handle: OpaquePointer?

    init(url: URL) throws {
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK else {
            sqlite3_close(handle)
            handle = nil
            throw FixtureSQLiteError(message: "open failed with code \(result)")
        }
    }

    deinit { close() }

    func execute(_ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errorMessage)
            throw FixtureSQLiteError(message: message)
        }
    }

    /// Takes and keeps an exclusive lock, as Chromium does on `History` for as
    /// long as the browser runs. Other connections then fail with "database is locked".
    func holdExclusiveLock() throws {
        try execute("PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE; COMMIT;")
    }

    func close() {
        sqlite3_close(handle)
        handle = nil
    }

    /// The result code a plain read-only connection gets when it queries the
    /// database right now. `SQLITE_BUSY` confirms a fixture really is locked.
    static func readResultCode(at url: URL, query: String = "SELECT count(*) FROM sqlite_master;") -> Int32 {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            return sqlite3_errcode(handle)
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK else {
            return sqlite3_errcode(handle)
        }
        let result = sqlite3_step(statement)
        return result == SQLITE_ROW || result == SQLITE_DONE ? SQLITE_OK : result
    }
}

struct FixtureSQLiteError: Error {
    let message: String
}

enum LocalLibraryFixture {
    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-library-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Removes a fixture directory, first restoring permissions a test revoked.
    static func remove(_ directory: URL) {
        let fileManager = FileManager.default
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        if let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            }
        }
        try? fileManager.removeItem(at: directory)
    }

    static func revokeAccess(to url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    }

    /// A Chromium `History` database with one visited page and one download.
    @discardableResult
    static func makeChromiumHistory(at url: URL) throws -> FixtureSQLiteDatabase {
        let database = try FixtureSQLiteDatabase(url: url)
        try database.execute("""
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER);
            CREATE TABLE downloads (id INTEGER PRIMARY KEY, tab_url TEXT, target_path TEXT, start_time INTEGER, total_bytes INTEGER);
            INSERT INTO urls VALUES (1, 'https://fixture.example/history', 'Fixture history page', 3, 13400000000000000);
            INSERT INTO downloads VALUES (1, 'https://fixture.example/file.zip', '/Downloads/file.zip', 13400000000000000, 42);
            """)
        return database
    }

    /// A Safari `History.db` with two pages; the first was visited twice under different titles.
    @discardableResult
    static func makeSafariHistory(at url: URL) throws -> FixtureSQLiteDatabase {
        let database = try FixtureSQLiteDatabase(url: url)
        // visit_time counts seconds from 2001-01-01 UTC.
        // 788918400 = 2026-01-01T00:00:00Z, 788922000 = 2026-01-01T01:00:00Z, 757382400 = 2025-01-01T00:00:00Z.
        try database.execute("""
            CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT NOT NULL, domain_expansion TEXT, visit_count INTEGER NOT NULL);
            CREATE TABLE history_visits (id INTEGER PRIMARY KEY, history_item INTEGER NOT NULL, visit_time REAL NOT NULL, title TEXT);
            INSERT INTO history_items VALUES (1, 'https://fixture.example/safari', 'fixture', 2);
            INSERT INTO history_items VALUES (2, 'https://fixture.example/older', 'fixture', 1);
            INSERT INTO history_visits VALUES (1, 1, 788918400.0, 'Earlier title');
            INSERT INTO history_visits VALUES (2, 1, 788922000.5, 'Latest
            title');
            INSERT INTO history_visits VALUES (3, 2, 757382400.0, NULL);
            """)
        return database
    }
}
