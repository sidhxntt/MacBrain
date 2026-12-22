@testable import NotchBrain
import Foundation
import XCTest

final class BrowserProfileConnectorTests: XCTestCase {
    func testChromiumProfileIndexesBookmarksReadingListHistoryAndDownloads() async throws {
        let profile = try makeTemporaryDirectory()
        let bookmarks = """
        {
          "roots": {
            "bookmark_bar": { "children": [{ "type": "url", "id": "bookmark-1", "name": "NotchBrain", "url": "https://notchbrain.local" }] },
            "reading_list": { "children": [{ "type": "url", "id": "reading-1", "name": "Read later", "url": "https://example.com/later" }] }
          }
        }
        """
        try Data(bookmarks.utf8).write(to: profile.appendingPathComponent("Bookmarks"))
        try Self.placeholderDatabase.write(to: profile.appendingPathComponent("History"))
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Chrome · Default",
            configuration: SourceConnectorConfiguration(
                localPath: profile.path,
                browserKind: .chrome,
                browserProfileName: "Default"
            )
        )

        let documents = try await BrowserProfileConnector(
            reader: ChromiumFixtureReader(),
            tabProvider: EmptyBrowserTabProvider()
        ).sync(record: record)

        XCTAssertEqual(Set(documents.map { $0.metadata["dataType"] }), ["bookmark", "readingList", "history", "download"])
        XCTAssertTrue(documents.allSatisfy { $0.metadata["browser"] == "Chrome" })
        XCTAssertTrue(documents.contains { $0.metadata["url"] == "https://notchbrain.local" })
        XCTAssertTrue(documents.contains { $0.metadata["url"] == "https://example.com/download.zip" })
    }

    func testChromiumDatesAreStoredAsUTCInstants() async throws {
        let profile = try makeTemporaryDirectory()
        // Chromium's bookmarks file counts microseconds from 1601-01-01 UTC.
        let bookmarks = """
        {
          "roots": {
            "bookmark_bar": { "children": [
              { "type": "url", "id": "dated", "name": "Dated", "url": "https://dated.example", "date_added": "13432089600000000" },
              { "type": "url", "id": "undated", "name": "Undated", "url": "https://undated.example", "date_added": "0" }
            ] }
          }
        }
        """
        try Data(bookmarks.utf8).write(to: profile.appendingPathComponent("Bookmarks"))
        try Self.placeholderDatabase.write(to: profile.appendingPathComponent("History"))

        let documents = try await BrowserProfileConnector(
            reader: ChromiumFixtureReader(),
            tabProvider: EmptyBrowserTabProvider()
        ).sync(record: chromeRecord(profile))
        let expected = ConnectorMetadataDate.instant("2026-08-25T00:00:00Z")

        let dated = try XCTUnwrap(documents.first { $0.metadata["url"] == "https://dated.example" })
        XCTAssertEqual(dated.metadata["timestamp"], "2026-08-25T00:00:00Z")
        XCTAssertEqual(dated.createdAt, expected)
        let undated = try XCTUnwrap(documents.first { $0.metadata["url"] == "https://undated.example" })
        XCTAssertNil(undated.metadata["timestamp"])
        XCTAssertNil(undated.createdAt)
        // SQLite's `datetime()` text is UTC without a zone; it gains the `Z`.
        let history = try XCTUnwrap(documents.first { $0.metadata["dataType"] == "history" })
        XCTAssertEqual(history.metadata["timestamp"], "2026-08-25T00:00:00Z")
        XCTAssertEqual(history.modifiedAt, expected)
        XCTAssertNil(history.createdAt, "A visit is not when the page was created")
        let download = try XCTUnwrap(documents.first { $0.metadata["dataType"] == "download" })
        XCTAssertEqual(download.metadata["timestamp"], "2026-08-25T00:00:00Z")
        XCTAssertEqual(download.createdAt, expected)
    }

    func testChromiumTimesNeverRecordedHaveNoDate() async throws {
        let profile = try makeTemporaryDirectory()
        let database = try FixtureSQLiteDatabase(url: profile.appendingPathComponent("History"))
        // 0 is Chromium's "never"; converted as a time it would be 1601-01-01.
        try database.execute("""
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER);
            CREATE TABLE downloads (id INTEGER PRIMARY KEY, tab_url TEXT, target_path TEXT, start_time INTEGER, total_bytes INTEGER);
            INSERT INTO urls VALUES (1, 'https://never.example/', 'Never', 0, 0);
            INSERT INTO urls VALUES (2, 'https://dated.example/', 'Dated', 1, 13432089600000000);
            INSERT INTO downloads VALUES (1, 'https://never.example/file.zip', '/Downloads/file.zip', 0, 42);
            """)
        database.close()

        let documents = try await BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider())
            .sync(record: chromeRecord(profile))

        let never = try XCTUnwrap(documents.first { $0.metadata["url"] == "https://never.example/" })
        XCTAssertNil(never.metadata["timestamp"])
        XCTAssertNil(never.createdAt)
        XCTAssertNil(never.modifiedAt)
        let download = try XCTUnwrap(documents.first { $0.metadata["dataType"] == "download" })
        XCTAssertNil(download.metadata["timestamp"])
        XCTAssertNil(download.createdAt)
        let dated = try XCTUnwrap(documents.first { $0.metadata["url"] == "https://dated.example/" })
        XCTAssertEqual(dated.metadata["timestamp"], "2026-08-25T00:00:00Z")
    }

    func testFirefoxTimesNeverRecordedHaveNoDate() async throws {
        let profile = try makeTemporaryDirectory()
        let database = try FixtureSQLiteDatabase(url: profile.appendingPathComponent("places.sqlite"))
        // Firefox counts microseconds from 1970; 0 would read as 1970-01-01.
        try database.execute("""
            CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_date INTEGER);
            CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, type INTEGER, fk INTEGER, parent INTEGER, title TEXT, dateAdded INTEGER);
            CREATE TABLE moz_anno_attributes (id INTEGER PRIMARY KEY, name TEXT);
            CREATE TABLE moz_annos (id INTEGER PRIMARY KEY, place_id INTEGER, anno_attribute_id INTEGER, content TEXT, dateAdded INTEGER);
            INSERT INTO moz_places VALUES (1, 'https://never.example/', 'Never', 1, 0);
            INSERT INTO moz_bookmarks VALUES (1, 2, NULL, 0, 'Menu', 0);
            INSERT INTO moz_bookmarks VALUES (2, 1, 1, 1, 'Never', 0);
            INSERT INTO moz_anno_attributes VALUES (1, 'downloads/destinationFileURI');
            INSERT INTO moz_annos VALUES (1, 1, 1, 'file:///Downloads/a.pdf', 0);
            """)
        database.close()
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Firefox · Work",
            configuration: SourceConnectorConfiguration(localPath: profile.path, browserKind: .firefox, browserProfileName: "Work")
        )

        let documents = try await BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider()).sync(record: record)

        XCTAssertEqual(Set(documents.map { $0.metadata["dataType"] }), ["bookmark", "history", "download"])
        XCTAssertTrue(documents.allSatisfy { $0.metadata["timestamp"] == nil && $0.createdAt == nil && $0.modifiedAt == nil })
    }

    func testFirefoxProfileIndexesPlacesBookmarksHistoryDownloadsAndReadingList() async throws {
        let profile = try makeTemporaryDirectory()
        try Self.placeholderDatabase.write(to: profile.appendingPathComponent("places.sqlite"))
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Firefox · Work",
            configuration: SourceConnectorConfiguration(
                localPath: profile.path,
                browserKind: .firefox,
                browserProfileName: "Work"
            )
        )

        let documents = try await BrowserProfileConnector(
            reader: FirefoxFixtureReader(),
            tabProvider: EmptyBrowserTabProvider()
        ).sync(record: record)

        XCTAssertEqual(Set(documents.map { $0.metadata["dataType"] }), ["bookmark", "readingList", "history", "download"])
        XCTAssertTrue(documents.allSatisfy { $0.metadata["browser"] == "Firefox" })
        XCTAssertTrue(documents.contains { $0.metadata["url"] == "https://mozilla.org" })
        XCTAssertTrue(documents.allSatisfy { $0.metadata["timestamp"] == "2026-08-25T00:00:00Z" })
    }

    func testOpenTabsAppendWithoutBlockingStoredProfileDocuments() async throws {
        let profile = try makeTemporaryDirectory()
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Arc · Default",
            configuration: SourceConnectorConfiguration(
                localPath: profile.path,
                browserKind: .arc,
                browserProfileName: "Default"
            )
        )
        let connector = BrowserProfileConnector(
            reader: EmptyBrowserReader(),
            tabProvider: FixedBrowserTabProvider(tabs: [
                BrowserTabSnapshot(title: "NotchBrain tab", url: "https://notchbrain.local/tab")
            ])
        )

        let documents = try await connector.sync(record: record)

        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(documents[0].metadata["dataType"], "openTab")
        XCTAssertEqual(documents[0].metadata["browser"], "Arc")
        XCTAssertEqual(documents[0].metadata["url"], "https://notchbrain.local/tab")
    }

    func testSafariProfileIndexesBookmarksAndReadingList() async throws {
        let profile = try makeTemporaryDirectory()
        let bookmarks: [String: Any] = [
            "Children": [
                ["Title": "Favorites", "Children": [["Title": "NotchBrain", "URLString": "https://notchbrain.local"]]],
                ["Title": "Reading List", "Children": [["Title": "Read later", "URLString": "https://example.com/later"]]]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: bookmarks, format: .binary, options: 0)
        try data.write(to: profile.appendingPathComponent("Bookmarks.plist"))
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Safari · Safari",
            configuration: SourceConnectorConfiguration(localPath: profile.path, browserKind: .safari, browserProfileName: "Safari")
        )

        let documents = try await BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider()).sync(record: record)

        XCTAssertEqual(Set(documents.map { $0.metadata["dataType"] }), ["bookmark", "readingList"])
        XCTAssertTrue(documents.allSatisfy { $0.metadata["browser"] == "Safari" })
    }

    func testSafariProfileIndexesHistoryFromHistoryDatabase() async throws {
        let profile = try makeTemporaryDirectory()
        let bookmarks: [String: Any] = [
            "Children": [["Title": "Favorites", "Children": [["Title": "NotchBrain", "URLString": "https://notchbrain.local"]]]]
        ]
        try PropertyListSerialization.data(fromPropertyList: bookmarks, format: .binary, options: 0)
            .write(to: profile.appendingPathComponent("Bookmarks.plist"))
        try LocalLibraryFixture.makeSafariHistory(at: profile.appendingPathComponent("History.db")).close()

        let documents = try await BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider())
            .sync(record: safariRecord(profile))

        XCTAssertEqual(documents.filter { $0.metadata["dataType"] == "bookmark" }.count, 1)
        let history = documents.filter { $0.metadata["dataType"] == "history" }
        XCTAssertEqual(history.map(\.externalID), ["safari:history:1", "safari:history:2"], "Most recently visited first")
        // The page title is the one recorded by the latest visit, flattened to one line.
        XCTAssertEqual(history[0].title, "Latest title")
        XCTAssertEqual(history[0].metadata["url"], "https://fixture.example/safari")
        XCTAssertEqual(history[0].metadata["timestamp"], "2026-01-01T01:00:00Z")
        XCTAssertEqual(history[0].metadata["visitCount"], "2")
        XCTAssertEqual(history[0].sourceLabel, "Safari · history")
        // A visit without a title falls back to the URL.
        XCTAssertEqual(history[1].title, "https://fixture.example/older")
        XCTAssertEqual(history[1].metadata["timestamp"], "2025-01-01T00:00:00Z")
        XCTAssertNotNil(try? Date("2026-01-01T01:00:00Z", strategy: .iso8601))
    }

    func testSafariHistoryWithoutFullDiskAccessNeedsAuthorization() async throws {
        let profile = try makeTemporaryDirectory()
        let historyURL = profile.appendingPathComponent("History.db")
        try LocalLibraryFixture.makeSafariHistory(at: historyURL).close()
        try LocalLibraryFixture.revokeAccess(to: historyURL)

        await assertSyncThrows(
            BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider()),
            record: safariRecord(profile),
            .permissionDenied("NotchBrain needs Full Disk Access to read Safari history. Enable it in System Settings, then reauthorize.")
        )
    }

    func testSafariBookmarksWithoutFullDiskAccessNeedAuthorization() async throws {
        let profile = try makeTemporaryDirectory()
        let bookmarksURL = profile.appendingPathComponent("Bookmarks.plist")
        try PropertyListSerialization.data(fromPropertyList: ["Children": [Any]()], format: .binary, options: 0)
            .write(to: bookmarksURL)
        try LocalLibraryFixture.revokeAccess(to: bookmarksURL)

        await assertSyncThrows(
            BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider()),
            record: safariRecord(profile),
            .permissionDenied("NotchBrain needs Full Disk Access to read Safari bookmarks. Enable it in System Settings, then reauthorize.")
        )
    }

    func testProfileFolderThatCannotBeListedNeedsAuthorizationInsteadOfLookingEmpty() async throws {
        let profile = try makeTemporaryDirectory()
        try LocalLibraryFixture.makeSafariHistory(at: profile.appendingPathComponent("History.db")).close()
        try LocalLibraryFixture.revokeAccess(to: profile)

        await assertSyncThrows(
            BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider()),
            record: safariRecord(profile),
            .permissionDenied("NotchBrain needs Full Disk Access to read the Safari profile folder. Enable it in System Settings, then reauthorize.")
        )
    }

    func testChromiumHistoryLockedByRunningBrowserIsReadFromPrivateCopy() async throws {
        let profile = try makeTemporaryDirectory()
        let historyURL = profile.appendingPathComponent("History")
        let runningBrowser = try LocalLibraryFixture.makeChromiumHistory(at: historyURL)
        try runningBrowser.holdExclusiveLock()
        defer { runningBrowser.close() }
        let snapshots = profile.appendingPathComponent("snapshots", isDirectory: true)
        let reader = BrowserDatabaseReader(
            options: .init(busyTimeoutMilliseconds: 50, snapshotParentDirectory: snapshots, copyFallback: true)
        )

        let documents = try await BrowserProfileConnector(reader: reader, tabProvider: EmptyBrowserTabProvider())
            .sync(record: chromeRecord(profile))

        XCTAssertEqual(Set(documents.map { $0.metadata["dataType"] }), ["history", "download"])
        XCTAssertTrue(documents.contains { $0.metadata["url"] == "https://fixture.example/history" })
        XCTAssertTrue(documents.contains { $0.metadata["url"] == "https://fixture.example/file.zip" })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: snapshots.path), [], "The private copy is deleted")
    }

    func testChromiumHistoryFailureFailsTheSyncInsteadOfReturningBookmarksOnly() async throws {
        let profile = try makeTemporaryDirectory()
        try Data(#"{"roots":{"bookmark_bar":{"children":[{"type":"url","id":"1","name":"Kept","url":"https://kept.example"}]}}}"#.utf8)
            .write(to: profile.appendingPathComponent("Bookmarks"))
        try Self.placeholderDatabase.write(to: profile.appendingPathComponent("History"))
        let failure = ConnectorError.sourceUnavailable("Chrome history is locked by another app and could not be read. Quit that app, then sync again.")

        await assertSyncThrows(
            BrowserProfileConnector(reader: FailingBrowserReader(error: failure), tabProvider: EmptyBrowserTabProvider()),
            record: chromeRecord(profile),
            failure
        )
    }

    func testChromiumHistoryWithUnexpectedSchemaIsAnErrorNotAnEmptyProfile() async throws {
        let profile = try makeTemporaryDirectory()
        try FixtureSQLiteDatabase(url: profile.appendingPathComponent("History")).execute("CREATE TABLE other (id INTEGER);")

        await assertSyncThrows(
            BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider()),
            record: chromeRecord(profile),
            .sourceUnavailable("Chrome history could not be read.")
        )
    }

    func testChromiumBookmarksReadFailuresSurface() async throws {
        let denied = try makeTemporaryDirectory()
        let deniedBookmarks = denied.appendingPathComponent("Bookmarks")
        try Data(#"{"roots":{}}"#.utf8).write(to: deniedBookmarks)
        try LocalLibraryFixture.revokeAccess(to: deniedBookmarks)
        await assertSyncThrows(
            BrowserProfileConnector(reader: EmptyBrowserReader(), tabProvider: EmptyBrowserTabProvider()),
            record: chromeRecord(denied),
            .permissionDenied("NotchBrain needs Full Disk Access to read Chrome bookmarks. Enable it in System Settings, then reauthorize.")
        )

        let malformed = try makeTemporaryDirectory()
        try Data("not json".utf8).write(to: malformed.appendingPathComponent("Bookmarks"))
        await assertSyncThrows(
            BrowserProfileConnector(reader: EmptyBrowserReader(), tabProvider: EmptyBrowserTabProvider()),
            record: chromeRecord(malformed),
            .malformedContent("Chrome bookmarks are not in a format NotchBrain can read.")
        )
    }

    func testFirefoxPlacesFailureFailsTheSync() async throws {
        let profile = try makeTemporaryDirectory()
        try Self.placeholderDatabase.write(to: profile.appendingPathComponent("places.sqlite"))
        let failure = ConnectorError.permissionDenied("NotchBrain needs Full Disk Access to read Firefox history and bookmarks.")
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Firefox · Work",
            configuration: SourceConnectorConfiguration(localPath: profile.path, browserKind: .firefox, browserProfileName: "Work")
        )

        await assertSyncThrows(
            BrowserProfileConnector(reader: FailingBrowserReader(error: failure), tabProvider: EmptyBrowserTabProvider()),
            record: record,
            failure
        )
    }

    func testProfilesWithNoStoredDataSyncAsGenuinelyEmpty() async throws {
        let chromium = try makeTemporaryDirectory()
        try Data("{}".utf8).write(to: chromium.appendingPathComponent("Preferences"))
        let safari = try makeTemporaryDirectory()
        let firefox = try makeTemporaryDirectory()
        let firefoxRecord = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Firefox · Work",
            configuration: SourceConnectorConfiguration(localPath: firefox.path, browserKind: .firefox, browserProfileName: "Work")
        )
        // A reader that fails proves no database read is attempted for files that do not exist.
        let connector = BrowserProfileConnector(
            reader: FailingBrowserReader(error: .failed("No database should be read")),
            tabProvider: EmptyBrowserTabProvider()
        )

        for record in [chromeRecord(chromium), safariRecord(safari), firefoxRecord] {
            let documents = try await connector.sync(record: record)
            XCTAssertTrue(documents.isEmpty, record.displayName)
        }
    }

    func testChromiumForkWithoutUsableDownloadsTableStillIndexesHistory() async throws {
        // Chromium forks drop or reshape `downloads`; that must not cost the profile its history.
        let schemas = [
            "",
            "CREATE TABLE downloads (id INTEGER PRIMARY KEY, guid TEXT, current_path TEXT);",
        ]
        for downloadsSchema in schemas {
            let profile = try makeTemporaryDirectory()
            try FixtureSQLiteDatabase(url: profile.appendingPathComponent("History")).execute("""
                CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER);
                INSERT INTO urls VALUES (1, 'https://fixture.example/fork', 'Fork page', 2, 13400000000000000);
                \(downloadsSchema)
                """)

            let documents = try await BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider())
                .sync(record: chromeRecord(profile))

            XCTAssertEqual(documents.map { $0.metadata["dataType"] }, ["history"], downloadsSchema)
            XCTAssertEqual(documents.first?.metadata["url"], "https://fixture.example/fork")
        }
    }

    func testLockedChromiumForkWithoutDownloadsIsReadFromOneCopy() async throws {
        let profile = try makeTemporaryDirectory()
        let runningBrowser = try FixtureSQLiteDatabase(url: profile.appendingPathComponent("History"))
        try runningBrowser.execute("""
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER);
            INSERT INTO urls VALUES (1, 'https://fixture.example/fork', 'Fork page', 2, 13400000000000000);
            """)
        try runningBrowser.holdExclusiveLock()
        defer { runningBrowser.close() }
        let snapshots = profile.appendingPathComponent("snapshots", isDirectory: true)
        let reader = BrowserDatabaseReader(
            options: .init(busyTimeoutMilliseconds: 50, snapshotParentDirectory: snapshots, copyFallback: true)
        )

        let documents = try await BrowserProfileConnector(reader: reader, tabProvider: EmptyBrowserTabProvider())
            .sync(record: chromeRecord(profile))

        XCTAssertEqual(documents.map { $0.metadata["url"] }, ["https://fixture.example/fork"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: snapshots.path), [])
    }

    func testFirefoxForkWithoutDownloadAnnotationsStillIndexesBookmarksAndHistory() async throws {
        let profile = try makeTemporaryDirectory()
        try FixtureSQLiteDatabase(url: profile.appendingPathComponent("places.sqlite")).execute("""
            CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, last_visit_date INTEGER);
            CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, type INTEGER, fk INTEGER, parent INTEGER, title TEXT, dateAdded INTEGER);
            INSERT INTO moz_places VALUES (1, 'https://fixture.example/firefox', 'Firefox page', 4, 1780000000000000);
            INSERT INTO moz_bookmarks VALUES (1, 2, NULL, 0, 'Bookmarks Menu', 1780000000000000);
            INSERT INTO moz_bookmarks VALUES (2, 1, 1, 1, 'Saved page', 1780000000000000);
            """)
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Firefox · Work",
            configuration: SourceConnectorConfiguration(localPath: profile.path, browserKind: .firefox, browserProfileName: "Work")
        )

        let documents = try await BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider()).sync(record: record)

        XCTAssertEqual(documents.map { $0.metadata["dataType"] }, ["bookmark", "history"])
        XCTAssertEqual(documents.first?.metadata["folder"], "Bookmarks Menu")
    }

    func testAnOptionalTableDoesNotExcuseAnUnreadableRequiredTable() async throws {
        // `downloads` is fine but `urls` is not what Chromium writes: still an error, not an empty profile.
        let profile = try makeTemporaryDirectory()
        try FixtureSQLiteDatabase(url: profile.appendingPathComponent("History")).execute("""
            CREATE TABLE urls (id INTEGER PRIMARY KEY, address TEXT);
            CREATE TABLE downloads (id INTEGER PRIMARY KEY, tab_url TEXT, target_path TEXT, start_time INTEGER, total_bytes INTEGER);
            """)

        await assertSyncThrows(
            BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider()),
            record: chromeRecord(profile),
            .sourceUnavailable("Chrome history could not be read.")
        )
    }

    func testZeroByteDatabasesSyncAsEmptyInsteadOfFailing() async throws {
        // A browser creates its database files before it writes to them.
        let chromium = try makeTemporaryDirectory()
        try Data(#"{"roots":{"bookmark_bar":{"children":[{"type":"url","id":"1","name":"Kept","url":"https://kept.example"}]}}}"#.utf8)
            .write(to: chromium.appendingPathComponent("Bookmarks"))
        try Data().write(to: chromium.appendingPathComponent("History"))
        let safari = try makeTemporaryDirectory()
        try Data().write(to: safari.appendingPathComponent("History.db"))
        let firefox = try makeTemporaryDirectory()
        try Data().write(to: firefox.appendingPathComponent("places.sqlite"))
        let firefoxRecord = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Firefox · Work",
            configuration: SourceConnectorConfiguration(localPath: firefox.path, browserKind: .firefox, browserProfileName: "Work")
        )
        let connector = BrowserProfileConnector(tabProvider: EmptyBrowserTabProvider())

        let chromiumDocuments = try await connector.sync(record: chromeRecord(chromium))
        XCTAssertEqual(chromiumDocuments.map { $0.metadata["url"] }, ["https://kept.example"], "Bookmarks are still indexed")
        let safariDocuments = try await connector.sync(record: safariRecord(safari))
        XCTAssertTrue(safariDocuments.isEmpty)
        let firefoxDocuments = try await connector.sync(record: firefoxRecord)
        XCTAssertTrue(firefoxDocuments.isEmpty)
    }

    func testZeroByteDatabaseWithAWriteAheadLogIsStillRead() async throws {
        // The data of a database that has not been checkpointed yet lives in its `-wal`.
        let profile = try makeTemporaryDirectory()
        try Data().write(to: profile.appendingPathComponent("History"))
        try Data("pending pages".utf8).write(to: profile.appendingPathComponent("History-wal"))

        let documents = try await BrowserProfileConnector(
            reader: ChromiumFixtureReader(),
            tabProvider: EmptyBrowserTabProvider()
        ).sync(record: chromeRecord(profile))

        XCTAssertEqual(Set(documents.map { $0.metadata["dataType"] }), ["history", "download"])
    }

    func testOnlyBrowserDatabasesAreCopiedWhenLockedByDefault() {
        XCTAssertTrue(BrowserDatabaseReader.defaultOptions.copyFallback)
        XCTAssertFalse(LocalSQLiteAccess.Options().copyFallback, "Mail, Messages and Books do not copy unless they opt in")
    }

    /// Stands in for a database that a fake reader answers for.
    private static let placeholderDatabase = Data("placeholder".utf8)

    private func chromeRecord(_ profile: URL) -> ConnectorRecord {
        ConnectorRecord(
            kind: .browserProfile,
            displayName: "Chrome · Default",
            configuration: SourceConnectorConfiguration(localPath: profile.path, browserKind: .chrome, browserProfileName: "Default")
        )
    }

    private func safariRecord(_ profile: URL) -> ConnectorRecord {
        ConnectorRecord(
            kind: .browserProfile,
            displayName: "Safari · Safari",
            configuration: SourceConnectorConfiguration(localPath: profile.path, browserKind: .safari, browserProfileName: "Safari")
        )
    }

    private func assertSyncThrows(
        _ connector: BrowserProfileConnector,
        record: ConnectorRecord,
        _ expected: ConnectorError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            let documents = try await connector.sync(record: record)
            XCTFail("Expected \(expected), but the sync returned \(documents.count) documents", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ConnectorError, expected, file: file, line: line)
        }
    }

    private var temporaryDirectories: [URL] = []

    override func tearDown() {
        temporaryDirectories.forEach(LocalLibraryFixture.remove)
        temporaryDirectories = []
        super.tearDown()
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temporaryDirectories.append(url)
        return url
    }
}

private struct ChromiumFixtureReader: BrowserDatabaseReading {
    func read(databaseURL: URL, query: String) async throws -> String {
        if query.contains("downloads") {
            return "download-1\u{1F}https://example.com/download.zip\u{1F}download.zip\u{1F}2026-08-25 00:00:00\u{1F}42\n"
        }
        return "history-1\u{1F}https://example.com/history\u{1F}Visited page\u{1F}2026-08-25 00:00:00\u{1F}3\n"
    }
}

private struct FirefoxFixtureReader: BrowserDatabaseReading {
    func read(databaseURL: URL, query: String) async throws -> String {
        if query.contains("moz_bookmarks") {
            return "bookmark-1\u{1F}https://mozilla.org\u{1F}Mozilla\u{1F}Bookmarks Menu\u{1F}2026-08-25 00:00:00\nreading-1\u{1F}https://example.com/read\u{1F}Read later\u{1F}Reading List\u{1F}2026-08-25 00:00:00\n"
        }
        if query.contains("moz_annos") {
            return "download-1\u{1F}https://example.com/firefox-download\u{1F}report.pdf\u{1F}2026-08-25 00:00:00\u{1F}12\n"
        }
        return "history-1\u{1F}https://example.com/firefox-history\u{1F}Firefox history\u{1F}2026-08-25 00:00:00\u{1F}4\n"
    }
}

private struct FailingBrowserReader: BrowserDatabaseReading {
    let error: ConnectorError
    func read(databaseURL: URL, query: String) async throws -> String { throw error }
}

private struct EmptyBrowserReader: BrowserDatabaseReading {
    func read(databaseURL: URL, query: String) async throws -> String { "" }
}

private struct EmptyBrowserTabProvider: BrowserTabSnapshotProviding {
    func snapshots(for browser: BrowserKind) async -> [BrowserTabSnapshot] { [] }
}

private struct FixedBrowserTabProvider: BrowserTabSnapshotProviding {
    let tabs: [BrowserTabSnapshot]
    func snapshots(for browser: BrowserKind) async -> [BrowserTabSnapshot] { tabs }
}
