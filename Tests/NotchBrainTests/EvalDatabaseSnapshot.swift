import Foundation
import SQLite3

/// Copies a NotchBrain database for the eval harness without changing it.
enum EvalDatabaseSnapshot {
    enum Method: Equatable, Sendable {
        /// One consistent snapshot taken through SQLite's online backup API.
        case onlineBackup
        /// Plain copy of the database file and its `-wal` / `-shm` siblings.
        case fileCopy
    }

    struct BackupError: Error {
        let code: Int32
    }

    static let sidecarSuffixes = ["-wal", "-shm"]

    /// A database whose write-ahead log holds frames is open in the app or
    /// was left by an unclean exit, and copying its three files one by one
    /// can tear. It is read through a read-only connection and the online
    /// backup API, which yields one consistent file and leaves the database
    /// and its log as they are (SQLite may refresh the `-shm` index, as any
    /// reader does). A database with an empty or missing log is at rest: it
    /// is copied as files, which touches nothing. A failed backup also falls
    /// back to the file copy.
    @discardableResult
    static func copy(from source: URL, to destination: URL) throws -> Method {
        let fileManager = FileManager.default
        let logSize = (try? fileManager.attributesOfItem(atPath: source.path + "-wal")[.size]) as? Int
        if let logSize, logSize > 0 {
            do {
                try onlineBackup(from: source, to: destination)
                return .onlineBackup
            } catch {
                for suffix in [""] + sidecarSuffixes {
                    try? fileManager.removeItem(atPath: destination.path + suffix)
                }
            }
        }
        for suffix in [""] + sidecarSuffixes {
            let file = source.path + suffix
            guard fileManager.fileExists(atPath: file) else { continue }
            try fileManager.copyItem(atPath: file, toPath: destination.path + suffix)
        }
        return .fileCopy
    }

    static func onlineBackup(from source: URL, to destination: URL) throws {
        var sourceHandle: OpaquePointer?
        defer { sqlite3_close(sourceHandle) }
        var code = sqlite3_open_v2(source.path, &sourceHandle, SQLITE_OPEN_READONLY, nil)
        guard code == SQLITE_OK else { throw BackupError(code: code) }
        sqlite3_busy_timeout(sourceHandle, 5_000)

        var destinationHandle: OpaquePointer?
        defer { sqlite3_close(destinationHandle) }
        code = sqlite3_open_v2(
            destination.path,
            &destinationHandle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
            nil
        )
        guard code == SQLITE_OK else { throw BackupError(code: code) }

        guard let backup = sqlite3_backup_init(destinationHandle, "main", sourceHandle, "main") else {
            throw BackupError(code: sqlite3_errcode(destinationHandle))
        }
        // All pages in one step: a single read transaction on the source.
        var attempts = 0
        repeat {
            code = sqlite3_backup_step(backup, -1)
            attempts += 1
            if code == SQLITE_BUSY || code == SQLITE_LOCKED { sqlite3_sleep(100) }
        } while (code == SQLITE_BUSY || code == SQLITE_LOCKED) && attempts < 50
        let finishCode = sqlite3_backup_finish(backup)
        guard code == SQLITE_DONE else { throw BackupError(code: code) }
        guard finishCode == SQLITE_OK else { throw BackupError(code: finishCode) }
    }
}
