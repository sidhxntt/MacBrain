import Foundation

/// Where the Apple Books library database is, or why it cannot be used.
enum BooksLibraryLocation: Equatable, Sendable {
    case found(URL)
    /// Books has never created a library on this Mac.
    case missing
    /// The Books container exists but macOS will not let the app look inside.
    case permissionDenied
}

struct BooksConnector: SourceConnector {
    let kind: SourceConnectorKind = .books
    let reader: any LocalSQLiteReading
    let databaseURL: URL?
    let libraryLocator: @Sendable () -> BooksLibraryLocation

    init(
        reader: any LocalSQLiteReading = LocalSQLiteReader(),
        databaseURL: URL? = nil,
        libraryLocator: @escaping @Sendable () -> BooksLibraryLocation = { BooksLibraryLocator.locate() }
    ) {
        self.reader = reader
        self.databaseURL = databaseURL
        self.libraryLocator = libraryLocator
    }

    /// Core Data dates Books may keep per asset: when it joined the library
    /// and when it was last opened. Older libraries can lack either column,
    /// so each is read only when the table has it.
    static let dateColumns = (added: "ZCREATIONDATE", lastOpened: "ZLASTOPENDATE")

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        let databaseURL = try resolvedDatabaseURL()
        let columnsOutput = try await reader.read(
            databaseURL: databaseURL,
            queries: ["SELECT name FROM pragma_table_info('ZBKLIBRARYASSET');"],
            sourceName: "your Apple Books library"
        )[0]
        let columns = Set(columnsOutput.split(whereSeparator: \.isNewline).map { $0.uppercased() })
        let output = try await reader.read(
            databaseURL: databaseURL,
            queries: [Self.libraryQuery(columns: columns)],
            sourceName: "your Apple Books library"
        )[0]
        return output.split(whereSeparator: \.isNewline).compactMap { row in
            let parts = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4 || parts.count == 6 else { return nil }
            let added = parts.count == 6 ? Self.positiveDate(parts[4]) : nil
            let lastOpened = parts.count == 6 ? Self.positiveDate(parts[5]) : nil
            var metadata = ["author": parts[2], "path": parts[3]]
            if let added { metadata["added"] = ConnectorMetadataDate.instantString(added) }
            if let lastOpened { metadata["lastOpened"] = ConnectorMetadataDate.instantString(lastOpened) }
            return ConnectorDocument(
                connectorID: record.id,
                externalID: parts[0].isEmpty ? parts[1] : parts[0],
                title: parts[1].isEmpty ? "Untitled book" : parts[1],
                text: "Author: \(parts[2])\nLibrary path: \(parts[3])",
                sourceLabel: "Apple Books",
                createdAt: added,
                modifiedAt: lastOpened ?? added,
                metadata: metadata
            )
        }
    }

    /// Six columns whatever the schema: a date column the table lacks is ''.
    /// Core Data counts seconds from 2001-01-01 UTC; 0 means never.
    static func libraryQuery(columns: Set<String>) -> String {
        func date(_ column: String) -> String {
            guard columns.contains(column) else { return "''" }
            return "COALESCE(strftime('%Y-%m-%dT%H:%M:%SZ', NULLIF(\(column), 0) + 978307200, 'unixepoch'), '')"
        }
        return """
            SELECT ZASSETID, COALESCE(ZTITLE, ''), COALESCE(ZAUTHOR, ''), COALESCE(ZPATH, ''), \
            \(date(dateColumns.added)), \(date(dateColumns.lastOpened)) \
            FROM ZBKLIBRARYASSET WHERE ZTITLE IS NOT NULL;
            """
    }

    private static func positiveDate(_ text: String) -> Date? {
        ConnectorMetadataDate.parsedInstant(text).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }

    private func resolvedDatabaseURL() throws -> URL {
        if let databaseURL { return databaseURL }
        switch libraryLocator() {
        case .found(let url):
            return url
        case .permissionDenied:
            throw LocalLibraryReadFailure.permissionDenied.connectorError(source: "your Apple Books library")
        case .missing:
            // A library that was never created is reported as unavailable. An
            // empty result is reserved for a library that was read and holds no books.
            throw ConnectorError.sourceUnavailable(
                "Apple Books has no local library on this Mac yet. Open Books, add a book, then sync again."
            )
        }
    }
}

/// Reads a local SQLite library. Each result is one line per row with columns
/// separated by U+001F. Failures are thrown as `ConnectorError`.
protocol LocalSQLiteReading: Sendable {
    func read(databaseURL: URL, query: String) async throws -> String

    /// Runs several queries against one open of the database, so a locked
    /// library is copied once rather than once per query. `sourceName` names
    /// the library in error messages, for example "Safari history".
    func read(databaseURL: URL, queries: [String], sourceName: String) async throws -> [String]
}

extension LocalSQLiteReading {
    func read(databaseURL: URL, queries: [String], sourceName: String) async throws -> [String] {
        var outputs: [String] = []
        for query in queries {
            outputs.append(try await read(databaseURL: databaseURL, query: query))
        }
        return outputs
    }
}

/// Read-only feasibility check for replacing Apple Mail AppleScript access with
/// the local Mail store. It intentionally queries SQLite schema metadata only.
struct AppleMailLocalStoreProbe: Sendable {
    let reader: any LocalSQLiteReading
    let databaseLocator: @Sendable () -> URL?

    init(
        reader: any LocalSQLiteReading = LocalSQLiteReader(),
        databaseLocator: @escaping @Sendable () -> URL? = { AppleMailStoreLocator.firstExistingDatabase() }
    ) {
        self.reader = reader
        self.databaseLocator = databaseLocator
    }

    func run() async throws -> AppleMailLocalStoreProbeResult {
        guard let databaseURL = databaseLocator() else {
            throw ConnectorError.sourceUnavailable("NotchBrain could not find Apple Mail’s local index on this Mac.")
        }
        let output = try await reader.read(
            databaseURL: databaseURL,
            query: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name;"
        )
        let tableNames = output.split(whereSeparator: \.isNewline).map(String.init)
        guard !tableNames.isEmpty else {
            throw ConnectorError.sourceUnavailable("Apple Mail’s local index is present but has no readable schema.")
        }
        return AppleMailLocalStoreProbeResult(databaseURL: databaseURL, tableNames: tableNames)
    }
}

struct AppleMailLocalStoreProbeResult: Sendable {
    let databaseURL: URL
    let tableNames: [String]
}

/// The production `LocalSQLiteReading`. The read-only open, busy timeout,
/// locked-copy fallback and error classification live in
/// `LocalSQLiteAccess.withDatabase`; call that directly when a connector needs
/// typed rows or BLOB columns rather than this text encoding.
actor LocalSQLiteReader: LocalSQLiteReading {
    static let defaultSourceName = "this local library"

    private let options: LocalSQLiteAccess.Options

    init(options: LocalSQLiteAccess.Options = LocalSQLiteAccess.Options()) {
        self.options = options
    }

    func read(databaseURL: URL, query: String) throws -> String {
        try outputs(databaseURL: databaseURL, queries: [query], sourceName: Self.defaultSourceName)[0]
    }

    // `async` so that callers holding the concrete type resolve to this
    // method; a synchronous one loses to the protocol's default implementation.
    func read(databaseURL: URL, queries: [String], sourceName: String) async throws -> [String] {
        try outputs(databaseURL: databaseURL, queries: queries, sourceName: sourceName)
    }

    private func outputs(databaseURL: URL, queries: [String], sourceName: String) throws -> [String] {
        do {
            return try LocalSQLiteAccess.withDatabase(at: databaseURL, options: options) { connection in
                try queries.map { query in
                    let lines = try connection.rows(query).map { $0.joined(separator: "\u{1F}") }
                    return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
                }
            }
        } catch let failure as LocalLibraryReadFailure {
            throw failure.connectorError(source: sourceName)
        }
    }

    /// Maps a bare SQLite message to a connector error. Reads classify by
    /// result code; this remains for callers that only have the text.
    nonisolated static func connectorError(for message: String) -> ConnectorError {
        LocalSQLiteStatus.failure(forMessage: message).connectorError(source: defaultSourceName)
    }
}

enum BooksLibraryLocator {
    /// Library folders in preference order, with the file names Books uses in each.
    private static let libraryFolders: [(path: String, isDatabase: @Sendable (String) -> Bool)] = [
        (
            "Library/Containers/com.apple.iBooksX/Data/Documents/BKLibrary",
            { $0.hasPrefix("BKLibrary") && $0.hasSuffix(".sqlite") }
        ),
        (
            "Library/Containers/com.apple.BKAgentService/Data/Documents/iBooks/Books",
            { $0 == "Metadata.sqlite" }
        ),
    ]

    static func locate(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> BooksLibraryLocation {
        var permissionDenied = false
        for folder in libraryFolders {
            let folderURL = home.appending(path: folder.path)
            switch LocalLibraryFile.presence(of: folderURL) {
            case .missing:
                continue
            case .permissionDenied:
                permissionDenied = true
                continue
            case .present:
                break
            }
            do {
                let names = try LocalLibraryFile.entryNames(inDirectory: folderURL)
                // When the folder holds more than one library database, the
                // one Books is using is the one it wrote last; recent writes
                // may still be in its `-wal`. The first name wins a tie.
                let candidates = names.filter(folder.isDatabase).sorted().map { name in
                    let url = folderURL.appending(path: name)
                    let modified = [url, URL(fileURLWithPath: url.path + "-wal")]
                        .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
                        .max()
                    return (url: url, modified: modified ?? .distantPast)
                }
                if let newest = candidates.max(by: { $0.modified < $1.modified }) {
                    return .found(newest.url)
                }
            } catch {
                permissionDenied = permissionDenied || (error as? LocalLibraryReadFailure) == .permissionDenied
            }
        }
        return permissionDenied ? .permissionDenied : .missing
    }
}

private func localReadError(for source: String, error: Error) -> ConnectorError {
    let nsError = error as NSError
    if nsError.code == NSFileReadNoPermissionError || nsError.domain == NSPOSIXErrorDomain {
        return .permissionDenied("NotchBrain needs Full Disk Access to read \(source). Enable it in System Settings, then reauthorize.")
    }
    return .sourceUnavailable("\(source) is unavailable on this Mac.")
}

private func nonEmpty(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}
