import Foundation
import os
import SQLite3

/// Why a local library owned by another app (a SQLite store, plist or JSON
/// file) could not be read. Connectors map this to a `ConnectorError` so a
/// failed read is never reported as an empty source.
enum LocalLibraryReadFailure: Error, Equatable, Sendable {
    /// The file does not exist.
    case missing
    /// macOS refused the read (Full Disk Access or folder permission).
    case permissionDenied
    /// Another app holds the database locked, and it was not read from a
    /// private copy: the caller did not ask for one, or the copy failed.
    case locked
    /// The file exists and is readable but is not a usable library (corrupt, unexpected schema, I/O error).
    case unreadable

    /// Classifies a Foundation file error from a read (`Data(contentsOf:)`,
    /// listing a directory, the source side of a copy).
    init(fileError error: any Error) {
        let nsError = error as NSError
        let posixCode = Self.posixCode(of: nsError)
        let cocoaCode = nsError.domain == NSCocoaErrorDomain ? nsError.code : nil
        if Self.isWriteFailure(error) {
            // A refused or failed write says nothing about read access to the
            // library, so it must never ask the user for Full Disk Access.
            self = .unreadable
        } else if cocoaCode == NSFileReadNoPermissionError || posixCode == EPERM || posixCode == EACCES {
            self = .permissionDenied
        } else if cocoaCode == NSFileReadNoSuchFileError || cocoaCode == NSFileNoSuchFileError
            || posixCode == ENOENT
        {
            self = .missing
        } else {
            self = .unreadable
        }
    }

    /// `source` names what was being read in sentence-internal form, for
    /// example "Safari history" or "this local library".
    func connectorError(source: String) -> ConnectorError {
        let subject = source.prefix(1).uppercased() + source.dropFirst()
        switch self {
        case .permissionDenied:
            return .permissionDenied(
                "MacBrain needs Full Disk Access to read \(source). Enable it in System Settings, then reauthorize."
            )
        case .locked:
            return .sourceUnavailable(
                "\(subject) is locked by another app and could not be read. Quit that app, then sync again."
            )
        case .missing:
            return .sourceUnavailable("\(subject) was not found on this Mac.")
        case .unreadable:
            return .sourceUnavailable("\(subject) could not be read.")
        }
    }

    /// True for Foundation's write-side file errors (`NSFileWrite…`), which
    /// `FileManager.copyItem` reports when the destination is the problem.
    static func isWriteFailure(_ error: any Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSCocoaErrorDomain else { return false }
        return (NSFileWriteUnknownError...NSFileWriteUnsupportedSchemeError).contains(nsError.code)
            || nsError.code == NSFileWriteOutOfSpaceError
            || nsError.code == NSFileWriteVolumeReadOnlyError
    }

    static func posixCode(of error: NSError) -> Int32? {
        if error.domain == NSPOSIXErrorDomain { return Int32(error.code) }
        guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return nil }
        return posixCode(of: underlying)
    }
}

/// Permission-aware file checks for libraries that live in protected folders.
/// `FileManager.fileExists` answers "no" both for a missing file and for one
/// macOS will not let the app see, which is how a denied read used to look empty.
enum LocalLibraryFile {
    enum Presence: Equatable, Sendable {
        case present
        case missing
        case permissionDenied
    }

    static func presence(of url: URL) -> Presence {
        var info = stat()
        if lstat(url.path, &info) == 0 { return .present }
        if errno == EPERM || errno == EACCES { return .permissionDenied }

        // The path looks absent. A protected ancestor hides its children, so
        // confirm the nearest existing ancestor can actually be listed.
        var ancestor = url.deletingLastPathComponent()
        while ancestor.path != "/", lstat(ancestor.path, &info) != 0 {
            if errno == EPERM || errno == EACCES { return .permissionDenied }
            ancestor = ancestor.deletingLastPathComponent()
        }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: ancestor.path)
        } catch {
            if LocalLibraryReadFailure(fileError: error) == .permissionDenied { return .permissionDenied }
        }
        return .missing
    }

    /// Names of the entries in a directory. Throws `LocalLibraryReadFailure`.
    static func entryNames(inDirectory url: URL) throws -> Set<String> {
        do {
            return Set(try FileManager.default.contentsOfDirectory(atPath: url.path))
        } catch {
            throw LocalLibraryReadFailure(fileError: error)
        }
    }

    /// Contents of a file. Throws `LocalLibraryReadFailure`.
    static func data(at url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw LocalLibraryReadFailure(fileError: error)
        }
    }
}

/// A SQLite result code with the context needed to tell a locked database
/// from a permission denial.
struct LocalSQLiteStatus: Error, Equatable, Sendable {
    /// Extended result code.
    let resultCode: Int32
    /// `sqlite3_system_errno`, only meaningful for CANTOPEN and IOERR.
    let systemErrno: Int32
    let message: String

    var primaryCode: Int32 { resultCode & 0xFF }

    init(resultCode: Int32, systemErrno: Int32 = 0, message: String = "") {
        self.resultCode = resultCode
        self.systemErrno = systemErrno
        self.message = message
    }

    fileprivate init(handle: OpaquePointer?, fallbackCode: Int32) {
        guard let handle else {
            self.init(resultCode: fallbackCode, message: "Unable to open SQLite database.")
            return
        }
        let code = sqlite3_extended_errcode(handle)
        self.init(
            resultCode: code == SQLITE_OK ? fallbackCode : code,
            systemErrno: sqlite3_system_errno(handle),
            message: String(cString: sqlite3_errmsg(handle))
        )
    }

    var failure: LocalLibraryReadFailure {
        switch primaryCode {
        case SQLITE_PERM, SQLITE_AUTH:
            return .permissionDenied
        case SQLITE_BUSY, SQLITE_LOCKED:
            return .locked
        case SQLITE_CANTOPEN, SQLITE_IOERR:
            if systemErrno == EPERM || systemErrno == EACCES { return .permissionDenied }
            if primaryCode == SQLITE_CANTOPEN, systemErrno == ENOENT { return .missing }
            let fromMessage = Self.failure(forMessage: message)
            return fromMessage == .permissionDenied ? .permissionDenied : .unreadable
        default:
            return Self.failure(forMessage: message)
        }
    }

    /// True when the live database cannot be read in place but a private copy
    /// might be: it is locked by its owner, needs journal recovery that a
    /// read-only connection cannot perform, or its WAL index cannot be mapped
    /// or created. The last case is CANTOPEN with ENOENT even though the
    /// database file itself exists, which `withDatabase` has already checked.
    var warrantsSnapshot: Bool {
        switch primaryCode {
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_READONLY, SQLITE_PROTOCOL:
            return true
        case SQLITE_CANTOPEN, SQLITE_IOERR:
            return failure != .permissionDenied
        default:
            return false
        }
    }

    /// The codes of this failure for the log: no message text, which can
    /// quote schema names, and no path beyond the caller's file name.
    func diagnostic(file: String, stage: String) -> String {
        "file=\(file) stage=\(stage) sqlite=\(primaryCode) extended=\(resultCode) errno=\(systemErrno)"
    }

    /// Text-only classification, used when no result code is available.
    static func failure(forMessage message: String) -> LocalLibraryReadFailure {
        let lowered = message.lowercased()
        if lowered.contains("database is locked") || lowered.contains("table is locked") {
            return .locked
        }
        if lowered.contains("permission denied") || lowered.contains("authorization denied")
            || lowered.contains("operation not permitted")
        {
            return .permissionDenied
        }
        return .unreadable
    }
}

/// One result row of a `LocalSQLiteConnection` query.
struct LocalSQLiteRow {
    fileprivate let statement: OpaquePointer

    var columnCount: Int { Int(sqlite3_column_count(statement)) }

    func isNull(_ index: Int) -> Bool {
        sqlite3_column_type(statement, Int32(index)) == SQLITE_NULL
    }

    /// Column value as text; NULL reads as the empty string.
    func text(_ index: Int) -> String {
        guard !isNull(index), let text = sqlite3_column_text(statement, Int32(index)) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, Int32(index)))
        return String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self)
    }

    /// Column value as raw bytes; NULL reads as nil.
    func data(_ index: Int) -> Data? {
        guard !isNull(index) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, Int32(index)))
        guard count > 0, let bytes = sqlite3_column_blob(statement, Int32(index)) else { return Data() }
        return Data(bytes: bytes, count: count)
    }
}

/// An open database handed to the body of `LocalSQLiteAccess.withDatabase`.
/// Valid only for the duration of that call.
struct LocalSQLiteConnection {
    static let heartbeatRowInterval = 500

    fileprivate let handle: OpaquePointer

    /// Runs `query` and calls `body` once per result row. SQLite failures are
    /// thrown as `LocalSQLiteStatus`; let them propagate so `withDatabase` can
    /// fall back to a private copy and map the error.
    func forEachRow(_ query: String, _ body: (LocalSQLiteRow) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw LocalSQLiteStatus(handle: handle, fallbackCode: SQLITE_ERROR)
        }
        defer { sqlite3_finalize(statement) }

        // A large library is read for minutes. One beat per query and per
        // page of rows tells the sync watchdog the read is alive.
        SyncHeartbeat.beat()
        var rowCount = 0
        let row = LocalSQLiteRow(statement: statement)
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rowCount += 1
                if rowCount.isMultiple(of: Self.heartbeatRowInterval) {
                    SyncHeartbeat.beat()
                }
                try body(row)
            case SQLITE_DONE:
                return
            default:
                throw LocalSQLiteStatus(handle: handle, fallbackCode: SQLITE_ERROR)
            }
        }
    }

    /// Every result row of `query` with each column read as text.
    func rows(_ query: String) throws -> [[String]] {
        var rows: [[String]] = []
        try forEachRow(query) { row in
            rows.append((0..<row.columnCount).map(row.text))
        }
        return rows
    }
}

/// Read access to SQLite libraries owned by other apps (browser history,
/// Books, Mail, Messages).
enum LocalSQLiteAccess {
    struct Options: Sendable {
        /// How long a read waits for a short-lived lock before the database is
        /// treated as locked. Browsers hold their lock for as long as they
        /// run, so waiting longer does not help.
        var busyTimeoutMilliseconds: Int32 = 1_000
        /// Where private copies of locked databases are created and deleted.
        var snapshotParentDirectory: URL = FileManager.default.temporaryDirectory
        /// Whether a database that cannot be read in place may be copied to
        /// `snapshotParentDirectory` and read there.
        ///
        /// Off by default. The copy puts the library's contents outside the
        /// folder macOS protects for as long as the read takes, so only a
        /// connector whose library is locked in normal use (browser history
        /// while the browser runs) opts in. Without it a locked database is
        /// reported as `locked` after the busy timeout.
        var copyFallback = false

        init(
            busyTimeoutMilliseconds: Int32 = 1_000,
            snapshotParentDirectory: URL = FileManager.default.temporaryDirectory,
            copyFallback: Bool = false
        ) {
            self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
            self.snapshotParentDirectory = snapshotParentDirectory
            self.copyFallback = copyFallback
        }
    }

    static let snapshotDirectoryPrefix = "MacBrain-sqlite-snapshot-"
    /// Copies left behind by builds from before the product was renamed. They
    /// are swept like current ones so that a crash under the old name does
    /// not leave a copy of a library in the temporary directory for good.
    static let legacySnapshotDirectoryPrefix = "NotchBrain-sqlite-snapshot-"
    /// A copy whose owning process still appears to be running is only removed
    /// once it is older than this, which covers a process ID that was reused.
    private static let staleSnapshotAge: TimeInterval = 3_600
    private static let logger = Logger(subsystem: "com.macbrain.app", category: "local-library")
    private static let sweptSnapshotParents = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Opens `databaseURL` read-only with a busy timeout and runs `body`.
    ///
    /// With `options.copyFallback`, a live database that cannot be read in
    /// place (Chromium and Firefox keep theirs locked while running) is copied
    /// with its `-wal`, `-shm` and `-journal` companions to a private
    /// temporary directory, `body` runs against the copy, and the copy is
    /// deleted. `body` may therefore run twice and must only read: collect
    /// results in its return value rather than in captured state.
    ///
    /// Throws `LocalLibraryReadFailure` for every SQLite or file failure;
    /// other errors thrown by `body` propagate unchanged.
    static func withDatabase<T>(
        at databaseURL: URL,
        options: Options = Options(),
        _ body: (LocalSQLiteConnection) throws -> T
    ) throws -> T {
        removeAbandonedSnapshotsOnce(in: options.snapshotParentDirectory)
        try checkReadable(databaseURL)
        do {
            return try open(databaseURL, flags: SQLITE_OPEN_READONLY, options: options, body)
        } catch let status as LocalSQLiteStatus {
            let diagnostic = status.diagnostic(file: databaseURL.lastPathComponent, stage: "live")
            let liveFailure = liveFailure(
                for: status,
                databaseExists: FileManager.default.fileExists(atPath: databaseURL.path)
            )
            guard options.copyFallback, status.warrantsSnapshot else {
                logger.error("SQLite read failed: \(diagnostic, privacy: .public)")
                throw liveFailure
            }
            do {
                let result = try withSnapshot(of: databaseURL, liveFailure: liveFailure, options: options, body)
                // Expected on every sync of a running browser, so not an error.
                logger.info("SQLite read served from a private copy: \(diagnostic, privacy: .public)")
                return result
            } catch let failure as LocalLibraryReadFailure {
                logger.error("SQLite read failed, and so did its private copy: \(diagnostic, privacy: .public)")
                throw failure
            }
        }
    }

    /// What a failed read of the live database is reported as. SQLite's "no
    /// such file" for a database that is there means a journal file it could
    /// neither find nor create, so the library is unreadable rather than missing.
    static func liveFailure(for status: LocalSQLiteStatus, databaseExists: Bool) -> LocalLibraryReadFailure {
        let failure = status.failure
        return failure == .missing && databaseExists ? .unreadable : failure
    }

    private static func checkReadable(_ databaseURL: URL) throws {
        var info = stat()
        guard stat(databaseURL.path, &info) == 0 else {
            throw unavailableFile(databaseURL, errno: errno)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw LocalLibraryReadFailure.unreadable }
        guard access(databaseURL.path, R_OK) == 0 else {
            throw unavailableFile(databaseURL, errno: errno)
        }
    }

    private static func unavailableFile(_ databaseURL: URL, errno code: Int32) -> LocalLibraryReadFailure {
        if code != ENOENT {
            logger.error(
                "SQLite file check failed: file=\(databaseURL.lastPathComponent, privacy: .public) errno=\(code, privacy: .public)"
            )
        }
        return readFailure(forErrno: code)
    }

    private static func readFailure(forErrno code: Int32) -> LocalLibraryReadFailure {
        switch code {
        case EPERM, EACCES: .permissionDenied
        case ENOENT: .missing
        default: .unreadable
        }
    }

    private static func open<T>(
        _ url: URL,
        flags: Int32,
        options: Options,
        _ body: (LocalSQLiteConnection) throws -> T
    ) throws -> T {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil)
        defer { sqlite3_close(handle) }
        guard result == SQLITE_OK, let handle else {
            throw LocalSQLiteStatus(handle: handle, fallbackCode: result)
        }
        sqlite3_busy_timeout(handle, options.busyTimeoutMilliseconds)
        return try body(LocalSQLiteConnection(handle: handle))
    }

    private static func withSnapshot<T>(
        of databaseURL: URL,
        liveFailure: LocalLibraryReadFailure,
        options: Options,
        _ body: (LocalSQLiteConnection) throws -> T
    ) throws -> T {
        let fileManager = FileManager.default
        let fileName = databaseURL.lastPathComponent
        // The process ID in the name lets a later launch recognise a copy
        // whose owner died before deleting it.
        let directory = options.snapshotParentDirectory.appendingPathComponent(
            "\(snapshotDirectoryPrefix)\(getpid())-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            logCopyFailure(error, file: fileName)
            throw liveFailure
        }
        defer { try? fileManager.removeItem(at: directory) }

        let snapshotURL = directory.appendingPathComponent("snapshot.sqlite")
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let source = URL(fileURLWithPath: databaseURL.path + suffix)
            let destination = URL(fileURLWithPath: snapshotURL.path + suffix)
            do {
                try fileManager.copyItem(at: source, to: destination)
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            } catch {
                let failure = LocalLibraryReadFailure(fileError: error)
                if failure == .missing, !suffix.isEmpty {
                    // Companion files only exist while a journal is active.
                    continue
                }
                logCopyFailure(error, file: fileName + suffix)
                // `checkReadable` passed for the database, so only a refused
                // read of the database file itself can mean macOS withholds
                // access. A companion file or the destination failing is not a
                // Full Disk Access problem, and reporting it as one would park
                // the source in "Permission needed", which is never retried.
                throw suffix.isEmpty && failure == .permissionDenied ? failure : liveFailure
            }
        }

        do {
            // Read-write so SQLite can replay the copied WAL or roll back a
            // copied hot journal; a read-only connection would trust the stale
            // `-shm` instead. Only the private copy is ever written.
            return try open(snapshotURL, flags: SQLITE_OPEN_READWRITE, options: options, body)
        } catch let status as LocalSQLiteStatus {
            logger.error("SQLite read failed: \(status.diagnostic(file: fileName, stage: "copy"), privacy: .public)")
            throw status.failure
        }
    }

    private static func logCopyFailure(_ error: any Error, file: String) {
        let nsError = error as NSError
        let posixCode = LocalLibraryReadFailure.posixCode(of: nsError) ?? 0
        logger.error(
            "SQLite copy failed: file=\(file, privacy: .public) domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public) errno=\(posixCode, privacy: .public)"
        )
    }

    /// Runs `removeAbandonedSnapshots` before a read with `parent`, whether or
    /// not that read ends up needing a copy, until a run leaves nothing
    /// behind. A copy that was kept because its process looked alive is
    /// examined again on the next read rather than at the next launch.
    private static func removeAbandonedSnapshotsOnce(in parent: URL) {
        let key = parent.standardizedFileURL.path
        guard !sweptSnapshotParents.withLock({ $0.contains(key) }) else { return }
        let keptACopy = removeAbandonedSnapshots(in: parent)
        if !keptACopy { sweptSnapshotParents.withLock { _ = $0.insert(key) } }
    }

    /// Removes private copies whose owner did not delete them: a crash or a
    /// force quit in the middle of a read leaves a full copy of the library
    /// behind, outside the folder macOS protects.
    ///
    /// A copy belongs to the process named in its directory. Copies of this
    /// process are in use and kept. Any other copy is removed at once unless
    /// its process is still running (a second instance mid-read), in which
    /// case it is removed once it is older than `staleSnapshotAge`.
    ///
    /// Called at app launch for the default directory and before reads.
    /// Returns true when a copy of another process was left in place, or one
    /// could not be removed, so that it is worth looking again later.
    @discardableResult
    static func removeAbandonedSnapshots(
        in parent: URL = FileManager.default.temporaryDirectory,
        now: Date = .now
    ) -> Bool {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.creationDateKey]
        ) else { return false }
        var keptACopy = false
        let cutoff = now.addingTimeInterval(-staleSnapshotAge)
        for entry in entries {
            let name = entry.lastPathComponent
            guard let prefix = [snapshotDirectoryPrefix, legacySnapshotDirectoryPrefix]
                .first(where: { name.hasPrefix($0) }) else { continue }
            let owner = name
                .dropFirst(prefix.count)
                .split(separator: "-", maxSplits: 1)
                .first
                .flatMap { pid_t($0) }
            if let owner, owner > 0 {
                if owner == getpid() { continue }
                let ownerIsRunning = kill(owner, 0) == 0 || errno == EPERM
                if ownerIsRunning {
                    let created = try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate
                    if let created, created >= cutoff {
                        keptACopy = true
                        continue
                    }
                }
            }
            do {
                try fileManager.removeItem(at: entry)
            } catch {
                keptACopy = true
                logCopyFailure(error, file: "abandoned-copy")
            }
        }
        return keptACopy
    }
}
