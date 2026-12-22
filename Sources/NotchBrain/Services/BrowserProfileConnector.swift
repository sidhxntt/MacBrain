import Foundation
import SQLite3

/// Reads a browser's SQLite libraries. Results use the `LocalSQLiteReading`
/// text encoding.
protocol BrowserDatabaseReading: LocalSQLiteReading {
    /// Runs every query against one open of the database, so a locked
    /// database is copied once. An `optional` query reads a table that
    /// Chromium and Firefox forks drop or reshape (downloads): when the
    /// database lacks that table or its columns the result is "" instead of a
    /// failed read. Every other failure is thrown as `ConnectorError`.
    func read(
        databaseURL: URL,
        required: [String],
        optional: [String],
        sourceName: String
    ) async throws -> (required: [String], optional: [String])
}

extension BrowserDatabaseReading {
    /// Treats every query as required. A reader that cannot tell an absent
    /// table from an unreadable database fails rather than guess.
    func read(
        databaseURL: URL,
        required: [String],
        optional: [String],
        sourceName: String
    ) async throws -> (required: [String], optional: [String]) {
        let outputs = try await read(databaseURL: databaseURL, queries: required + optional, sourceName: sourceName)
        return (Array(outputs.prefix(required.count)), Array(outputs.dropFirst(required.count)))
    }
}

/// The production `BrowserDatabaseReading`.
actor BrowserDatabaseReader: BrowserDatabaseReading {
    /// Browsers keep their history database locked while they run, so reads
    /// opt in to the private copy of a locked database.
    static let defaultOptions = LocalSQLiteAccess.Options(copyFallback: true)

    private let options: LocalSQLiteAccess.Options

    init(options: LocalSQLiteAccess.Options = BrowserDatabaseReader.defaultOptions) {
        self.options = options
    }

    func read(databaseURL: URL, query: String) throws -> String {
        try outputs(
            databaseURL: databaseURL, required: [query], optional: [],
            sourceName: LocalSQLiteReader.defaultSourceName
        ).required[0]
    }

    // `async` so these are chosen over the protocols' default implementations.
    func read(databaseURL: URL, queries: [String], sourceName: String) async throws -> [String] {
        try outputs(databaseURL: databaseURL, required: queries, optional: [], sourceName: sourceName).required
    }

    func read(
        databaseURL: URL,
        required: [String],
        optional: [String],
        sourceName: String
    ) async throws -> (required: [String], optional: [String]) {
        try outputs(databaseURL: databaseURL, required: required, optional: optional, sourceName: sourceName)
    }

    private func outputs(
        databaseURL: URL,
        required: [String],
        optional: [String],
        sourceName: String
    ) throws -> (required: [String], optional: [String]) {
        do {
            return try LocalSQLiteAccess.withDatabase(at: databaseURL, options: options) { connection in
                let requiredOutputs = try required.map { try Self.output(of: $0, in: connection) }
                let optionalOutputs = try optional.map { query in
                    do {
                        return try Self.output(of: query, in: connection)
                    } catch let status as LocalSQLiteStatus where status.primaryCode == SQLITE_ERROR {
                        // SQLite's generic error for a statement that names a
                        // table or column this database does not have.
                        return ""
                    }
                }
                return (requiredOutputs, optionalOutputs)
            }
        } catch let failure as LocalLibraryReadFailure {
            throw failure.connectorError(source: sourceName)
        }
    }

    private static func output(of query: String, in connection: LocalSQLiteConnection) throws -> String {
        let lines = try connection.rows(query).map { $0.joined(separator: "\u{1F}") }
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }
}

struct BrowserProfileConnector: SourceConnector {
    let kind: SourceConnectorKind = .browserProfile
    let reader: any BrowserDatabaseReading
    let tabProvider: any BrowserTabSnapshotProviding

    init(
        reader: any BrowserDatabaseReading = BrowserDatabaseReader(),
        tabProvider: any BrowserTabSnapshotProviding = BrowserTabSnapshotProvider()
    ) {
        self.reader = reader
        self.tabProvider = tabProvider
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        guard let browser = record.configuration.browserKind else {
            throw ConnectorError.invalidConfiguration("Choose a browser and profile folder before syncing.")
        }
        let access = try SecurityScopedLocalAccess(configuration: record.configuration)
        defer { access.stop() }
        guard FileManager.default.fileExists(atPath: access.url.path) else {
            throw ConnectorError.sourceUnavailable("The selected browser profile is no longer available.")
        }

        // Every stored-data read below either succeeds or throws. Returning
        // what happened to be readable would commit a partial generation and
        // drop previously indexed history, and a denied or locked profile
        // would look like an empty one.
        let profile = try ProfileFolder(
            url: access.url,
            browserName: record.configuration.browserDisplayName ?? browser.displayName
        )
        var documents: [ConnectorDocument]
        switch browser.engine {
        case .chromium:
            documents = try await chromiumDocuments(browser: browser, profile: profile, record: record)
        case .firefox:
            documents = try await firefoxDocuments(browser: browser, profile: profile, record: record)
        case .safari:
            documents = try await safariDocuments(browser: browser, profile: profile, record: record)
        case .webKit, .unknown:
            throw ConnectorError.sourceUnavailable("\(browser.displayName) does not expose a supported local profile format yet.")
        }
        // The stored data is read: bookmarks, and each database table through
        // the SQLite reader, which beats per query. Open tabs are one more step.
        SyncHeartbeat.beat()
        documents += await openTabDocuments(browser: browser, record: record)
        return documents
    }

    /// A profile folder whose listing succeeded. A file that is absent from
    /// the listing is genuinely absent (a profile with no bookmarks has no
    /// bookmarks file); a folder macOS will not list is a permission failure.
    private struct ProfileFolder {
        let url: URL
        let browserName: String
        private let entryNames: Set<String>

        init(url: URL, browserName: String) throws {
            self.url = url
            self.browserName = browserName
            do {
                entryNames = try LocalLibraryFile.entryNames(inDirectory: url)
            } catch let failure as LocalLibraryReadFailure {
                throw failure.connectorError(source: "the \(browserName) profile folder")
            }
        }

        /// URL of `name` inside the profile, or nil when the profile has no such file.
        func file(_ name: String) -> URL? {
            entryNames.contains(name) ? url.appendingPathComponent(name) : nil
        }

        /// URL of the database `name`, or nil when the profile has no such
        /// file or the file holds no data yet. A browser creates its database
        /// files before it writes to them, so a zero-byte one is an empty
        /// library rather than an unreadable one.
        func database(_ name: String) -> URL? {
            guard let fileURL = file(name) else { return nil }
            let hasNoData = Self.byteCount(of: fileURL) == 0
                && (Self.byteCount(of: URL(fileURLWithPath: fileURL.path + "-wal")) ?? 0) == 0
            return hasNoData ? nil : fileURL
        }

        /// Size of a regular file, or nil when it cannot be examined; the read
        /// that follows then reports why.
        private static func byteCount(of url: URL) -> Int64? {
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return Int64(info.st_size)
        }

        /// Contents of `name`, or nil when the profile has no such file.
        func data(_ name: String, sourceName: String) throws -> Data? {
            guard let fileURL = file(name) else { return nil }
            do {
                return try LocalLibraryFile.data(at: fileURL)
            } catch let failure as LocalLibraryReadFailure {
                throw failure.connectorError(source: sourceName)
            }
        }
    }

    private func chromiumDocuments(
        browser: BrowserKind,
        profile: ProfileFolder,
        record: ConnectorRecord
    ) async throws -> [ConnectorDocument] {
        var documents = try bookmarkDocuments(browser: browser, profile: profile, record: record)
        guard let historyURL = profile.database("History") else { return documents }

        let outputs = try await reader.read(
            databaseURL: historyURL,
            required: [chromiumHistoryQuery],
            optional: [chromiumDownloadsQuery],
            sourceName: "\(profile.browserName) history"
        )
        documents += historyDocuments(outputs.required[0], browser: browser, record: record)
        documents += downloadDocuments(outputs.optional[0], browser: browser, record: record)
        return documents
    }

    private func firefoxDocuments(
        browser: BrowserKind,
        profile: ProfileFolder,
        record: ConnectorRecord
    ) async throws -> [ConnectorDocument] {
        guard let databaseURL = profile.database("places.sqlite") else { return [] }

        let outputs = try await reader.read(
            databaseURL: databaseURL,
            required: [firefoxBookmarksQuery, firefoxHistoryQuery],
            optional: [firefoxDownloadsQuery],
            sourceName: "\(profile.browserName) history and bookmarks"
        )
        return firefoxBookmarkDocuments(outputs.required[0], browser: browser, record: record)
            + historyDocuments(outputs.required[1], browser: browser, record: record)
            + downloadDocuments(outputs.optional[0], browser: browser, record: record)
    }

    private func bookmarkDocuments(
        browser: BrowserKind,
        profile: ProfileFolder,
        record: ConnectorRecord
    ) throws -> [ConnectorDocument] {
        let sourceName = "\(profile.browserName) bookmarks"
        guard let data = try profile.data("Bookmarks", sourceName: sourceName), !data.isEmpty else { return [] }
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let roots = root["roots"] as? [String: Any]
        else {
            throw ConnectorError.malformedContent("\(sourceName) are not in a format NotchBrain can read.")
        }

        var documents: [ConnectorDocument] = []
        for (rootName, rootNode) in roots {
            guard let node = rootNode as? [String: Any] else { continue }
            walkBookmarkNode(
                node,
                browser: browser,
                record: record,
                path: [rootName],
                isReadingList: rootName.localizedCaseInsensitiveContains("reading"),
                documents: &documents
            )
        }
        return documents
    }

    private func walkBookmarkNode(
        _ node: [String: Any],
        browser: BrowserKind,
        record: ConnectorRecord,
        path: [String],
        isReadingList: Bool,
        documents: inout [ConnectorDocument]
    ) {
        let nodeTitle = node["name"] as? String ?? ""
        let nodeType = node["type"] as? String ?? ""
        let nextPath = nodeType == "folder" && !nodeTitle.isEmpty ? path + [nodeTitle] : path
        let readingList = isReadingList || nextPath.joined(separator: "/").localizedCaseInsensitiveContains("reading")

        if nodeType == "url", let url = node["url"] as? String, !url.isEmpty {
            let dataType = readingList ? "readingList" : "bookmark"
            documents.append(document(
                record: record,
                browser: browser,
                dataType: dataType,
                externalID: "\(dataType):\(node["id"] as? String ?? url)",
                title: nodeTitle.isEmpty ? url : nodeTitle,
                text: "URL: \(url)\nFolder: \(path.joined(separator: " / "))",
                url: url,
                date: ConnectorMetadataDate.chromiumDate(microsecondsSince1601: node["date_added"] as? String),
                extraMetadata: ["folder": path.joined(separator: " / ")]
            ))
        }

        for child in node["children"] as? [[String: Any]] ?? [] {
            walkBookmarkNode(
                child,
                browser: browser,
                record: record,
                path: nextPath,
                isReadingList: readingList,
                documents: &documents
            )
        }
    }

    private func firefoxBookmarkDocuments(_ output: String, browser: BrowserKind, record: ConnectorRecord) -> [ConnectorDocument] {
        rows(output).compactMap { row in
            guard row.count >= 5 else { return nil }
            let isReadingList = row[3].localizedCaseInsensitiveContains("reading")
            return document(
                record: record,
                browser: browser,
                dataType: isReadingList ? "readingList" : "bookmark",
                externalID: "bookmark:\(row[0])",
                title: row[2].isEmpty ? row[1] : row[2],
                text: "URL: \(row[1])\nFolder: \(row[3])",
                url: row[1],
                date: ConnectorMetadataDate.parsedInstant(row[4]),
                extraMetadata: ["folder": row[3]]
            )
        }
    }

    private func safariDocuments(
        browser: BrowserKind,
        profile: ProfileFolder,
        record: ConnectorRecord
    ) async throws -> [ConnectorDocument] {
        var documents: [ConnectorDocument] = []
        let bookmarksName = "\(profile.browserName) bookmarks"
        if let data = try profile.data("Bookmarks.plist", sourceName: bookmarksName), !data.isEmpty {
            guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw ConnectorError.malformedContent("\(bookmarksName) are not in a format NotchBrain can read.")
            }
            walkSafariBookmarkNode(root, browser: browser, record: record, path: [], readingList: false, documents: &documents)
        }

        if let historyURL = profile.database("History.db") {
            let outputs = try await reader.read(
                databaseURL: historyURL,
                queries: [safariHistoryQuery],
                sourceName: "\(profile.browserName) history"
            )
            documents += historyDocuments(outputs[0], browser: browser, record: record)
        }
        return documents
    }

    private func walkSafariBookmarkNode(
        _ node: [String: Any],
        browser: BrowserKind,
        record: ConnectorRecord,
        path: [String],
        readingList: Bool,
        documents: inout [ConnectorDocument]
    ) {
        let title = node["Title"] as? String ?? ""
        let nextPath = title.isEmpty ? path : path + [title]
        let isReadingList = readingList || nextPath.joined(separator: "/").localizedCaseInsensitiveContains("reading")

        if let url = node["URLString"] as? String, !url.isEmpty {
            let dataType = isReadingList ? "readingList" : "bookmark"
            documents.append(document(
                record: record,
                browser: browser,
                dataType: dataType,
                externalID: "\(dataType):\(url)",
                title: title.isEmpty ? url : title,
                text: "URL: \(url)\nFolder: \(path.joined(separator: " / "))",
                url: url,
                date: nil,
                extraMetadata: ["folder": path.joined(separator: " / ")]
            ))
        }

        for child in node["Children"] as? [[String: Any]] ?? [] {
            walkSafariBookmarkNode(child, browser: browser, record: record, path: nextPath, readingList: isReadingList, documents: &documents)
        }
    }

    private func historyDocuments(_ output: String, browser: BrowserKind, record: ConnectorRecord) -> [ConnectorDocument] {
        rows(output).compactMap { row in
            guard row.count >= 5 else { return nil }
            return document(
                record: record,
                browser: browser,
                dataType: "history",
                externalID: "history:\(row[0])",
                title: row[2].isEmpty ? row[1] : row[2],
                text: "URL: \(row[1])\nVisits: \(row[4])",
                url: row[1],
                date: ConnectorMetadataDate.parsedInstant(row[3]),
                extraMetadata: ["visitCount": row[4]]
            )
        }
    }

    private func downloadDocuments(_ output: String, browser: BrowserKind, record: ConnectorRecord) -> [ConnectorDocument] {
        rows(output).compactMap { row in
            guard row.count >= 5 else { return nil }
            return document(
                record: record,
                browser: browser,
                dataType: "download",
                externalID: "download:\(row[0])",
                title: row[2].isEmpty ? row[1] : row[2],
                text: "URL: \(row[1])\nDownloaded file: \(row[2])\nBytes: \(row[4])",
                url: row[1],
                date: ConnectorMetadataDate.parsedInstant(row[3]),
                extraMetadata: ["bytes": row[4]]
            )
        }
    }

    private func openTabDocuments(browser: BrowserKind, record: ConnectorRecord) async -> [ConnectorDocument] {
        guard browser != .genericChromium else { return [] }
        return await tabProvider.snapshots(for: browser).enumerated().map { offset, tab in
            document(
                record: record,
                browser: browser,
                dataType: "openTab",
                externalID: "openTab:\(offset):\(tab.url)",
                title: tab.title,
                text: "URL: \(tab.url)\nCurrent open tab",
                url: tab.url,
                date: nil
            )
        }
    }

    private func document(
        record: ConnectorRecord,
        browser: BrowserKind,
        dataType: String,
        externalID: String,
        title: String,
        text: String,
        url: String,
        date: Date?,
        extraMetadata: [String: String] = [:]
    ) -> ConnectorDocument {
        var metadata = extraMetadata
        let browserDisplayName = record.configuration.browserDisplayName ?? browser.displayName
        metadata["browser"] = browserDisplayName
        metadata["profile"] = record.configuration.browserProfileName ?? record.displayName
        metadata["dataType"] = dataType
        metadata["url"] = url
        // `timestamp` is a UTC instant in the `ConnectorMetadataDate` form:
        // the last visit of a history item, when a bookmark or reading-list
        // item was added, when a download started. The SQL queries give
        // SQLite's UTC `datetime()` text and Chromium bookmarks their raw
        // epoch, so every source is normalised here.
        // Browsers write 0 for "never"; that reads as 1601 or 1970, which is
        // not a date anything happened on.
        let date = date.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        if let date { metadata["timestamp"] = ConnectorMetadataDate.instantString(date) }
        let isVisit = dataType == "history"
        return ConnectorDocument(
            connectorID: record.id,
            externalID: "\(browser.rawValue):\(externalID)",
            title: title,
            text: text,
            sourceLabel: "\(browserDisplayName) · \(dataType)",
            createdAt: isVisit ? nil : date,
            modifiedAt: date,
            metadata: metadata
        )
    }

    private func rows(_ output: String) -> [[String]] {
        output.split(whereSeparator: \.isNewline).map {
            $0.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        }
    }
}

/// Chromium and Firefox store 0 for a time never recorded, so each time is
/// `NULLIF(x, 0)` before conversion: otherwise it reads as 1601 or 1970.
private let chromiumHistoryQuery = """
SELECT id, url, COALESCE(title, ''), COALESCE(datetime(NULLIF(last_visit_time, 0) / 1000000 - 11644473600, 'unixepoch'), ''), COALESCE(visit_count, 0)
FROM urls
ORDER BY last_visit_time DESC
LIMIT 10000;
"""

private let chromiumDownloadsQuery = """
SELECT id, COALESCE(tab_url, ''), COALESCE(target_path, ''), COALESCE(datetime(NULLIF(start_time, 0) / 1000000 - 11644473600, 'unixepoch'), ''), COALESCE(total_bytes, 0)
FROM downloads
ORDER BY start_time DESC;
"""

private let firefoxBookmarksQuery = """
SELECT b.id, p.url, COALESCE(b.title, p.title, ''), COALESCE(parent.title, ''), COALESCE(datetime(NULLIF(b.dateAdded, 0) / 1000000, 'unixepoch'), '')
FROM moz_bookmarks b
JOIN moz_places p ON p.id = b.fk
LEFT JOIN moz_bookmarks parent ON parent.id = b.parent
WHERE b.type = 1
ORDER BY b.dateAdded DESC;
"""

private let firefoxHistoryQuery = """
SELECT id, url, COALESCE(title, ''), COALESCE(datetime(NULLIF(last_visit_date, 0) / 1000000, 'unixepoch'), ''), COALESCE(visit_count, 0)
FROM moz_places
WHERE last_visit_date IS NOT NULL
ORDER BY last_visit_date DESC
LIMIT 10000;
"""

private let firefoxDownloadsQuery = """
SELECT a.id, COALESCE(p.url, ''), REPLACE(COALESCE(a.content, ''), 'file://', ''), COALESCE(datetime(NULLIF(a.dateAdded, 0) / 1000000, 'unixepoch'), ''), COALESCE(p.visit_count, 0)
FROM moz_annos a
JOIN moz_anno_attributes attr ON attr.id = a.anno_attribute_id
LEFT JOIN moz_places p ON p.id = a.place_id
WHERE attr.name = 'downloads/destinationFileURI'
ORDER BY a.dateAdded DESC;
"""

/// One row per visited page: `history_items` holds the URL, `history_visits`
/// holds each visit. The title comes from the most recent visit (SQLite takes
/// bare columns from the row that supplies `MAX`). `visit_time` counts seconds
/// from 2001-01-01 UTC. Line breaks in titles are flattened because rows are
/// newline-delimited.
private let safariHistoryQuery = """
SELECT i.id, i.url,
       REPLACE(REPLACE(COALESCE(v.title, ''), char(10), ' '), char(13), ' '),
       COALESCE(strftime('%Y-%m-%dT%H:%M:%SZ', MAX(v.visit_time) + 978307200, 'unixepoch'), ''),
       COALESCE(i.visit_count, 0)
FROM history_items i
JOIN history_visits v ON v.history_item = i.id
GROUP BY i.id
ORDER BY MAX(v.visit_time) DESC
LIMIT 10000;
"""
