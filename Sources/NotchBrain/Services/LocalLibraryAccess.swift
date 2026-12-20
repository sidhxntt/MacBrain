import Foundation
import SQLite3

/// Why a local library owned by another app (a SQLite store, plist or JSON
/// file) could not be read. Connectors map this to a `ConnectorError` so a
/// failed read is never reported as an empty source.
enum LocalLibraryReadFailure: Error, Equatable, Sendable {
    /// The file does not exist.
    case missing
    /// macOS refused the read (Full Disk Access or folder permission).
    case permissionDenied
    /// Another app holds the database locked and a private copy could not be read either.
    case locked
    /// The file exists and is readable but is not a usable library (corrupt, unexpected schema, I/O error).
    case unreadable

    /// Classifies a Foundation file error (`Data(contentsOf:)`, `FileManager` calls).
    init(fileError error: any Error) {
        let nsError = error as NSError
        let posixCode = Self.posixCode(of: nsError)
        let cocoaCode = nsError.domain == NSCocoaErrorDomain ? nsError.code : nil
        if cocoaCode == NSFileReadNoPermissionError || cocoaCode == NSFileWriteNoPermissionError
            || posixCode == EPERM || posixCode == EACCES
        {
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
                "NotchBrain needs Full Disk Access to read \(source). Enable it in System Settings, then reauthorize."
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

    private static func posixCode(of error: NSError) -> Int32? {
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
    /// read-only connection cannot perform, or its WAL index cannot be mapped.
    var warrantsSnapshot: Bool {
        switch primaryCode {
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_READONLY, SQLITE_PROTOCOL:
            return true
        case SQLITE_CANTOPEN, SQLITE_IOERR:
            return failure == .unreadable
        default:
            return false
        }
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

        let row = LocalSQLiteRow(statement: statement)
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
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

        init(
            busyTimeoutMilliseconds: Int32 = 1_000,
            snapshotParentDirectory: URL = FileManager.default.temporaryDirectory
        ) {
            self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
            self.snapshotParentDirectory = snapshotParentDirectory
        }
    }

    static let snapshotDirectoryPrefix = "NotchBrain-sqlite-snapshot-"
    private static let staleSnapshotAge: TimeInterval = 3_600

    /// Opens `databaseURL` read-only with a busy timeout and runs `body`.
    ///
    /// When the live database cannot be read in place (Chromium and Firefox
    /// keep theirs locked while running), the database and its `-wal`, `-shm`
    /// and `-journal` companions are copied to a private temporary directory,
    /// `body` runs against the copy, and the copy is deleted.
    ///
    /// `body` may therefore run twice and must only read: collect results in
    /// its return value rather than in captured state.
    ///
    /// Throws `LocalLibraryReadFailure` for every SQLite or file failure;
    /// other errors thrown by `body` propagate unchanged.
    static func withDatabase<T>(
        at databaseURL: URL,
        options: Options = Options(),
        _ body: (LocalSQLiteConnection) throws -> T
    ) throws -> T {
        try checkReadable(databaseURL)
        do {
            return try open(databaseURL, flags: SQLITE_OPEN_READONLY, options: options, body)
        } catch let status as LocalSQLiteStatus {
            guard status.warrantsSnapshot else { throw status.failure }
            return try withSnapshot(of: databaseURL, liveFailure: status.failure, options: options, body)
        }
    }

    private static func checkReadable(_ databaseURL: URL) throws {
        var info = stat()
        guard stat(databaseURL.path, &info) == 0 else {
            throw readFailure(forErrno: errno)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw LocalLibraryReadFailure.unreadable }
        guard access(databaseURL.path, R_OK) == 0 else {
            throw readFailure(forErrno: errno)
        }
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
        removeStaleSnapshots(in: options.snapshotParentDirectory)
        let directory = options.snapshotParentDirectory.appendingPathComponent(
            snapshotDirectoryPrefix + UUID().uuidString,
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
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
                switch LocalLibraryReadFailure(fileError: error) {
                case .permissionDenied:
                    throw LocalLibraryReadFailure.permissionDenied
                case .missing where !suffix.isEmpty:
                    // Companion files only exist while a journal is active.
                    continue
                default:
                    throw liveFailure
                }
            }
        }

        do {
            // Read-write so SQLite can replay the copied WAL or roll back a
            // copied hot journal; a read-only connection would trust the stale
            // `-shm` instead. Only the private copy is ever written.
            return try open(snapshotURL, flags: SQLITE_OPEN_READWRITE, options: options, body)
        } catch let status as LocalSQLiteStatus {
            throw status.failure
        }
    }

    /// Removes copies left behind by a run that was killed before its cleanup.
    private static func removeStaleSnapshots(in parent: URL) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.creationDateKey]
        ) else { return }
        let cutoff = Date.now.addingTimeInterval(-staleSnapshotAge)
        for entry in entries where entry.lastPathComponent.hasPrefix(snapshotDirectoryPrefix) {
            guard let created = try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  created < cutoff
            else { continue }
            try? fileManager.removeItem(at: entry)
        }
    }
}
