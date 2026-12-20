import Foundation

struct MessagesConnector: BatchedSourceConnector {
    let kind: SourceConnectorKind = .messages
    let reader: any LocalSQLiteReading
    let databaseURL: URL
    private let batchSize = 500

    init(
        reader: any LocalSQLiteReading = LocalSQLiteReader(),
        databaseURL: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Messages/chat.db")
    ) {
        self.reader = reader
        self.databaseURL = databaseURL
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await syncBatch(record: record).documents
    }

    func syncBatch(record: ConnectorRecord) async throws -> ConnectorSyncBatch {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw ConnectorError.sourceUnavailable("Messages history is unavailable on this Mac.")
        }
        guard FileManager.default.isReadableFile(atPath: databaseURL.path) else {
            throw ConnectorError.permissionDenied(
                "NotchBrain needs Full Disk Access to read Messages. Enable it in System Settings, then retry this source."
            )
        }
        let cursor = record.configuration.syncOffset
        let cutoff = record.configuration.initialSyncCompleted
            ? record.lastSuccessfulSync.map { Int($0.timeIntervalSinceReferenceDate) }
            : nil
        let cutoffClause = cutoff.map {
            "AND (CASE WHEN m.date > 1000000000000 THEN m.date / 1000000000 ELSE m.date END) > \($0)"
        } ?? ""
        let cursorClause = cursor.map { "AND m.ROWID < \($0)" } ?? ""
        let query = """
        SELECT m.ROWID, COALESCE(m.guid, ''), COALESCE(h.id, ''), COALESCE(m.text, ''),
               datetime((CASE WHEN m.date > 1000000000000 THEN m.date / 1000000000 ELSE m.date END) + 978307200, 'unixepoch'),
               COALESCE(c.chat_identifier, '')
        FROM message m
        LEFT JOIN handle h ON m.handle_id = h.ROWID
        LEFT JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
        LEFT JOIN chat c ON cmj.chat_id = c.ROWID
        WHERE m.text IS NOT NULL AND trim(m.text) != ''
        \(cutoffClause)
        \(cursorClause)
        ORDER BY m.ROWID DESC
        LIMIT \(batchSize);
        """
        let output = try await reader.read(databaseURL: databaseURL, query: query)
        let rows = output.split(whereSeparator: \.isNewline)
        let parsedRows: [(rowID: Int, document: ConnectorDocument)] = rows.compactMap { row in
            let parts = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 6, let rowID = Int(parts[0]) else { return nil }
            return (rowID, ConnectorDocument(
                connectorID: record.id,
                externalID: parts[1].isEmpty ? parts[0] : parts[1],
                title: parts[2].isEmpty ? "Message" : "Message with \(parts[2])",
                text: parts[3],
                sourceLabel: parts[5].isEmpty ? "Messages" : "Messages: \(parts[5])",
                metadata: ["senderOrHandle": parts[2], "date": parts[4], "chat": parts[5]]
            ))
        }
        let documents = parsedRows.map(\.document)
        let hasMore = parsedRows.count == batchSize
        let nextOffset = hasMore ? parsedRows.last?.rowID : nil
        let phase = record.configuration.initialSyncCompleted ? "new messages" : "message history"
        return ConnectorSyncBatch(
            documents: documents,
            nextOffset: nextOffset,
            initialSyncCompleted: record.configuration.initialSyncCompleted || !hasMore,
            progressDescription: "Indexed \(documents.count) \(phase) in this batch"
        )
    }
}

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

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        let databaseURL = try resolvedDatabaseURL()
        let query = "SELECT ZASSETID, COALESCE(ZTITLE, ''), COALESCE(ZAUTHOR, ''), COALESCE(ZPATH, '') FROM ZBKLIBRARYASSET WHERE ZTITLE IS NOT NULL;"
        let output = try await reader.read(
            databaseURL: databaseURL,
            queries: [query],
            sourceName: "your Apple Books library"
        )[0]
        return output.split(whereSeparator: \.isNewline).compactMap { row in
            let parts = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4 else { return nil }
            return ConnectorDocument(
                connectorID: record.id,
                externalID: parts[0].isEmpty ? parts[1] : parts[0],
                title: parts[1].isEmpty ? "Untitled book" : parts[1],
                text: "Author: \(parts[2])\nLibrary path: \(parts[3])",
                sourceLabel: "Apple Books",
                metadata: ["author": parts[2], "path": parts[3]]
            )
        }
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

/// Reads Apple Mail's local Envelope Index directly. This avoids serial Apple
/// events and lets the coordinator complete the historical sync in one run.
struct AppleMailLocalStoreConnector: BatchedSourceConnector {
    let kind: SourceConnectorKind = .appleMail
    let reader: any LocalSQLiteReading
    let databaseLocator: @Sendable () -> URL?
    private let batchSize = 200

    init(
        reader: any LocalSQLiteReading = LocalSQLiteReader(),
        databaseLocator: @escaping @Sendable () -> URL? = { AppleMailStoreLocator.firstExistingDatabase() }
    ) {
        self.reader = reader
        self.databaseLocator = databaseLocator
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await syncBatch(record: record).documents
    }

    func syncBatch(record: ConnectorRecord) async throws -> ConnectorSyncBatch {
        guard let databaseURL = databaseLocator() else {
            throw ConnectorError.sourceUnavailable("Apple Mail’s local index is unavailable on this Mac.")
        }
        // The first local pass deliberately ignores the old AppleScript offset.
        // Those offsets counted mailbox enumeration, not SQLite row IDs.
        let cursor = record.documentCount > 50 ? record.configuration.syncOffset : nil
        let cursorClause = cursor.map { "AND m.ROWID < \($0)" } ?? ""
        let output = try await reader.read(databaseURL: databaseURL, query: """
            SELECT m.ROWID, m.message_id, COALESCE(g.message_id_header, ''),
                   COALESCE(s.subject, ''), COALESCE(a.address, ''), COALESCE(a.comment, ''),
                   COALESCE(su.summary, ''), COALESCE(mb.url, ''), COALESCE(m.date_received, 0)
            FROM messages m
            LEFT JOIN subjects s ON s.ROWID = m.subject
            LEFT JOIN sender_addresses sa ON sa.sender = m.sender
            LEFT JOIN addresses a ON a.ROWID = sa.address
            LEFT JOIN summaries su ON su.ROWID = m.summary
            LEFT JOIN mailboxes mb ON mb.ROWID = m.mailbox
            LEFT JOIN message_global_data g ON g.message_id = m.message_id
            WHERE m.deleted = 0
            \(cursorClause)
            ORDER BY m.ROWID DESC
            LIMIT \(batchSize);
            """)
        var rows: [(rowID: Int, document: ConnectorDocument)] = []
        for rawRow in output.components(separatedBy: .newlines) where !rawRow.isEmpty {
            let values = rawRow.components(separatedBy: "\u{1F}")
            guard values.count == 9, let rowID = Int(values[0]) else { continue }
            let subject = nonEmpty(values[3]) ?? "Untitled email"
            let sender = nonEmpty(values[4]) ?? nonEmpty(values[5]) ?? "Unknown sender"
            let summary = nonEmpty(values[6]) ?? "No local message preview is available."
            let received = TimeInterval(values[8]) ?? 0
            rows.append((rowID: rowID, document: ConnectorDocument(
                connectorID: record.id,
                externalID: nonEmpty(values[2]) ?? "mail-row-\(rowID)",
                title: subject,
                text: "From: \(sender)\nMailbox: \(values[7])\n\n\(summary)",
                sourceLabel: "Apple Mail",
                createdAt: received > 0 ? Date(timeIntervalSince1970: received) : nil,
                modifiedAt: received > 0 ? Date(timeIntervalSince1970: received) : nil,
                metadata: ["sender": sender, "mailbox": values[7], "messageID": values[2]]
            )))
        }
        let hasMore = rows.count == batchSize
        return ConnectorSyncBatch(
            documents: rows.map(\.document),
            nextOffset: hasMore ? rows.last?.rowID : nil,
            initialSyncCompleted: !hasMore,
            progressDescription: "Indexed \(rows.count) mail history in this batch"
        )
    }
}

private enum AppleMailStoreLocator {
    static func firstExistingDatabase() -> URL? {
        let mailURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Mail")
        let candidates = ["V11", "V10", "V9", "V8", "V7"].map {
            mailURL.appending(path: "\($0)/MailData/Envelope Index")
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }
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
