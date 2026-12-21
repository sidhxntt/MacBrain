import Foundation
import SQLite3
@testable import NotchBrain

/// A `SyncClock` the test moves by hand, so a stall window of two minutes
/// passes in no time and exactly when the test says so.
final class ManualSyncClock: SyncClock, @unchecked Sendable {
    private struct Sleeper {
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var current: Duration = .zero
    private var sleepers: [UUID: Sleeper] = [:]
    private var cancelledBeforeRegistration = Set<UUID>()
    private var sleepCount = 0
    private var sleepCountWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func now() -> Duration {
        lock.withLock { current }
    }

    func sleep(until deadline: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                    sleepCount += 1
                    if cancelledBeforeRegistration.remove(id) != nil {
                        continuation.resume(throwing: CancellationError())
                    } else if deadline <= current {
                        continuation.resume()
                    } else {
                        sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    }
                    let satisfied = sleepCountWaiters.filter { $0.count <= sleepCount }
                    sleepCountWaiters.removeAll { $0.count <= sleepCount }
                    return satisfied.map(\.continuation)
                }
                waiters.forEach { $0.resume() }
            }
        } onCancel: {
            let sleeper: Sleeper? = lock.withLock {
                guard let sleeper = sleepers.removeValue(forKey: id) else {
                    cancelledBeforeRegistration.insert(id)
                    return nil
                }
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due: [Sleeper] = lock.withLock {
            current += duration
            let due = sleepers.filter { $0.value.deadline <= current }
            for id in due.keys { sleepers[id] = nil }
            return Array(due.values)
        }
        due.forEach { $0.continuation.resume() }
    }

    /// Returns once `sleep(until:)` has been called `count` times in total,
    /// which is how a test knows the watchdog has looked at the clock again.
    func waitForSleepCount(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let isSatisfied = lock.withLock {
                if sleepCount >= count { return true }
                sleepCountWaiters.append((count, continuation))
                return false
            }
            if isSatisfied { continuation.resume() }
        }
    }
}

/// Direct SQL against a fixture database file, for states the app's own API
/// cannot produce (an older schema, a row another build left behind).
enum RawSQLite {
    struct Failure: Error { let message: String }

    static func execute(_ sql: String, at url: URL) throws {
        try withConnection(at: url) { connection in
            guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
        }
    }

    static func integer(_ sql: String, at url: URL) throws -> Int {
        try withConnection(at: url) { connection in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw Failure(message: "The query returned no row.")
            }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    /// Runs `sql` with one BLOB bound to its single parameter.
    static func execute(_ sql: String, binding blob: Data, at url: URL) throws {
        try withConnection(at: url) { connection in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let bound = blob.withUnsafeBytes {
                sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(blob.count), transient)
            }
            guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else {
                throw Failure(message: String(cString: sqlite3_errmsg(connection)))
            }
        }
    }

    private static func withConnection<Result>(at url: URL, _ body: (OpaquePointer) throws -> Result) throws -> Result {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let connection else {
            throw Failure(message: "The fixture database could not be opened.")
        }
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 5_000)
        return try body(connection)
    }
}
