@testable import MacBrain
import Contacts
import Foundation
import XCTest

final class SourceConnectorTests: XCTestCase {
    func testPDFPagesBecomeSeparatelyCitableDocuments() {
        let root = URL(fileURLWithPath: "/tmp/work", isDirectory: true)
        let documents = LocalFileIndexer.pdfDocuments(
            pageTexts: ["First page evidence.", "Second page evidence."],
            url: root.appendingPathComponent("report.pdf"),
            relativePath: "report.pdf",
            connectorID: UUID(),
            sourceLabel: "Folder: Work",
            createdAt: nil,
            modifiedAt: nil
        )

        XCTAssertEqual(documents.count, 2)
        XCTAssertEqual(documents.map { $0.metadata["pageNumber"] }, ["1", "2"])
        XCTAssertEqual(documents.map(\.externalID), ["/tmp/work/report.pdf#page-1", "/tmp/work/report.pdf#page-2"])
    }

    func testFolderIndexesSupportedFilesRecursivelyAndSkipsExcludedDirectories() async throws {
        let directory = try makeTemporaryDirectory()
        let nestedDirectory = directory.appendingPathComponent("Projects/Launch", isDirectory: true)
        let excludedDirectory = directory.appendingPathComponent("node_modules/package", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: excludedDirectory, withIntermediateDirectories: true)
        try Data("# Launch\nShip Folder indexing.".utf8).write(to: nestedDirectory.appendingPathComponent("brief.md"))
        try Data("run: \n\techo local".utf8).write(to: directory.appendingPathComponent("Makefile"))
        try Data("Do not index me.".utf8).write(to: excludedDirectory.appendingPathComponent("package.txt"))
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Work",
            configuration: SourceConnectorConfiguration(localPath: directory.path)
        )

        let documents = try await FolderConnector().sync(record: record)

        XCTAssertEqual(documents.count, 2)
        let brief = try XCTUnwrap(documents.first { $0.metadata["relativePath"] == "Projects/Launch/brief.md" })
        XCTAssertEqual(brief.title, "Launch")
        XCTAssertTrue(documents.contains { $0.metadata["relativePath"] == "Makefile" })
    }

    func testFolderSyncPersistsFingerprintsForIncrementalRefresh() async throws {
        let directory = try makeTemporaryDirectory()
        try Data("# Brief\nInitial content".utf8).write(to: directory.appendingPathComponent("brief.md"))
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [FolderConnector()])
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Work",
            configuration: SourceConnectorConfiguration(localPath: directory.path)
        )

        let first = try await coordinator.sync(id: record.id)
        XCTAssertEqual(first.configuration.fileFingerprints.count, 1)

        let second = try await coordinator.sync(id: record.id)
        XCTAssertEqual(second.configuration.fileFingerprints, first.configuration.fileFingerprints)
        XCTAssertEqual(second.documentCount, 1)
    }

    func testFileBackedSyncQueuesOnlyChangedChunksForDownstreamIndexing() async throws {
        let directory = try makeTemporaryDirectory()
        try Data("# Brief\nIncremental indexing evidence".utf8).write(to: directory.appendingPathComponent("brief.md"))
        let database = try MacBrainDatabase(url: try temporaryStoreURL())
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL(), database: database)
        let jobs = IndexingJobCoordinator(database: database)
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: jobs,
            connectors: [FolderConnector()]
        )
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Work",
            configuration: SourceConnectorConfiguration(localPath: directory.path)
        )

        _ = try await coordinator.sync(id: record.id)
        let firstJobs = try await database.indexingJobs(sourceID: record.id)
        XCTAssertEqual(firstJobs.count, 2)
        XCTAssertTrue(firstJobs.allSatisfy { !$0.chunkIDs.isEmpty })

        _ = try await coordinator.sync(id: record.id)
        let secondJobs = try await database.indexingJobs(sourceID: record.id)
        XCTAssertEqual(secondJobs.count, 2)
    }

    func testSnapshotConnectorQueuesOnlyNewOrChangedChunksForIndexing() async throws {
        let database = try MacBrainDatabase(url: try temporaryStoreURL())
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL(), database: database)
        let jobs = IndexingJobCoordinator(database: database)
        let connector = SnapshotConnector(kind: .calendar)
        let coordinator = LocalSourceCoordinator(repository: repository, indexingJobs: jobs, connectors: [connector])
        let record = try await coordinator.create(kind: .calendar, displayName: "Apple Calendar", configuration: .init())
        await connector.setDocuments([
            ConnectorDocument(connectorID: record.id, externalID: "event-1", title: "One", text: "Initial event", sourceLabel: "Calendar")
        ])

        _ = try await coordinator.sync(id: record.id)
        let initialJobs = try await database.indexingJobs(sourceID: record.id)
        XCTAssertEqual(initialJobs.count, 2)

        _ = try await coordinator.sync(id: record.id)
        let unchangedJobs = try await database.indexingJobs(sourceID: record.id)
        XCTAssertEqual(unchangedJobs.count, 2)

        await connector.setDocuments([
            ConnectorDocument(connectorID: record.id, externalID: "event-1", title: "One", text: "Updated event", sourceLabel: "Calendar")
        ])
        _ = try await coordinator.sync(id: record.id)
        let changedJobs = try await database.indexingJobs(sourceID: record.id)
        XCTAssertEqual(changedJobs.count, 4)
    }

    func testFolderIndexesHiddenAndSecretFilesWhileSkippingDependencyAndBuildDirectories() async throws {
        let directory = try makeTemporaryDirectory()
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(".config", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("node_modules/package", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("dist", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("TOKEN=local-secret".utf8).write(to: directory.appendingPathComponent(".env"))
        try Data("TOKEN=local-secret".utf8).write(to: directory.appendingPathComponent(".env.local"))
        try Data("{\"apiKey\": \"local-secret\"}".utf8).write(
            to: directory.appendingPathComponent("credentials.json"))
        try Data("PRIVATE KEY".utf8).write(to: directory.appendingPathComponent("private.key"))
        try Data("CERTIFICATE".utf8).write(to: directory.appendingPathComponent("certificate.pem"))
        try Data("{\"theme\": \"dark\"}".utf8).write(
            to: directory.appendingPathComponent(".config/settings.json"))
        try Data("dependency".utf8).write(
            to: directory.appendingPathComponent("node_modules/package/index.txt"))
        try Data("built output".utf8).write(to: directory.appendingPathComponent("dist/app.txt"))
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Private work",
            configuration: SourceConnectorConfiguration(localPath: directory.path)
        )

        let documents = try await FolderConnector().sync(record: record)
        let paths = Set(documents.compactMap { $0.metadata["relativePath"] })

        XCTAssertFalse(paths.contains(".env"))
        XCTAssertFalse(paths.contains(".env.local"))
        XCTAssertFalse(paths.contains("credentials.json"))
        XCTAssertFalse(paths.contains("private.key"))
        XCTAssertFalse(paths.contains("certificate.pem"))
        XCTAssertTrue(paths.contains(".config/settings.json"))
        XCTAssertFalse(paths.contains("node_modules/package/index.txt"))
        XCTAssertFalse(paths.contains("dist/app.txt"))
    }

    func testFolderIndexesSingleLegacyTranscriptFileWithoutExposingTranscriptConnector() async throws {
        let directory = try makeTemporaryDirectory()
        let url = directory.appendingPathComponent("meeting.vtt")
        try Data("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nDecision: ship local sources.\n".utf8).write(to: url)
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Meeting",
            configuration: SourceConnectorConfiguration(localPath: url.path)
        )

        let documents = try await FolderConnector().sync(record: record)

        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(documents[0].text, "Decision: ship local sources.")
    }

    func testRepositoryDeduplicatesSameExternalContent() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let connectorID = UUID()
        let one = ConnectorDocument(connectorID: connectorID, externalID: "same", title: "One", text: "Duplicate", sourceLabel: "Test")
        let duplicate = ConnectorDocument(connectorID: connectorID, externalID: "same", title: "One", text: "Duplicate", sourceLabel: "Test")

        let count = try await repository.replaceDocuments(for: connectorID, with: [one, duplicate])
        let storedCount = await repository.documentCount(for: connectorID)

        XCTAssertEqual(count, 1)
        XCTAssertEqual(storedCount, 1)
    }

    func testRepositoryMergesConnectorBatchesWithoutDiscardingEarlierDocuments() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let connectorID = UUID()
        let first = ConnectorDocument(connectorID: connectorID, externalID: "one", title: "First", text: "One", sourceLabel: "Messages")
        let second = ConnectorDocument(connectorID: connectorID, externalID: "two", title: "Second", text: "Two", sourceLabel: "Messages")

        _ = try await repository.mergeDocuments(for: connectorID, with: [first])
        let count = try await repository.mergeDocuments(for: connectorID, with: [second])
        let storedCount = await repository.documentCount(for: connectorID)

        XCTAssertEqual(count, 2)
        XCTAssertEqual(storedCount, 2)
    }

    func testAutomaticRefreshSkipsRecentlySyncedSource() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let connector = CountingConnector(kind: .folder)
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector])
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Work",
            configuration: .init(),
            lastSuccessfulSync: .now
        )
        try await repository.save(record)

        let store = await MainActor.run { SourceLibraryStore(repository: repository, coordinator: coordinator) }
        await store.refreshConnectedSourcesIfDue(referenceDate: Date.now)

        let syncCount = await connector.syncCount()
        XCTAssertEqual(syncCount, 0)
    }

    @MainActor
    func testAutomaticRefreshRetriesFailedSourceWhenItIsDue() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let connector = CountingConnector(kind: .photos)
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector])
        var record = ConnectorRecord(
            kind: .photos,
            displayName: "Photos metadata",
            configuration: .init(),
            lastSuccessfulSync: .now.addingTimeInterval(-301)
        )
        record.status = .failed
        record.lastError = "database is locked"
        try await repository.save(record)
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)

        await store.refreshConnectedSourcesIfDue()

        let syncCount = await connector.syncCount()
        let savedRecord = await repository.record(id: record.id)
        XCTAssertEqual(syncCount, 1)
        XCTAssertEqual(savedRecord?.status, .ready)
    }

    func testSourceConfigurationDecodesLegacyDataWithoutBatchFields() throws {
        let data = Data("{\"accountName\":\"Personal\"}".utf8)

        let configuration = try JSONDecoder().decode(SourceConnectorConfiguration.self, from: data)

        XCTAssertEqual(configuration.accountName, "Personal")
        XCTAssertNil(configuration.syncOffset)
        XCTAssertFalse(configuration.initialSyncCompleted)
    }

    func testLegacyTranscriptKindMigratesToFolder() throws {
        let kind = try JSONDecoder().decode(SourceConnectorKind.self, from: Data("\"transcript\"".utf8))

        XCTAssertEqual(kind, .folder)
    }

    func testLegacySafariKindMigratesToBrowserProfiles() throws {
        let kind = try JSONDecoder().decode(SourceConnectorKind.self, from: Data("\"safari\"".utf8))

        XCTAssertEqual(kind, .browserProfile)
    }

    func testLegacySafariRecordMigratesPausedUntilUserSelectsABrowserProfile() async throws {
        let storeURL = try temporaryStoreURL()
        let id = UUID().uuidString
        let data = Data("""
        {
          "schemaVersion": 1,
          "records": [{
            "id": "\(id)",
            "kind": "safari",
            "displayName": "Safari",
            "configuration": {},
            "status": "ready",
            "documentCount": 3
          }],
          "documents": []
        }
        """.utf8)
        try data.write(to: storeURL)

        let repository = LocalSourceRepository(fileURL: storeURL)
        let records = await repository.allRecords()
        let record = try XCTUnwrap(records.first)

        XCTAssertEqual(record.kind, .browserProfile)
        XCTAssertEqual(record.status, .paused)
        XCTAssertTrue(record.lastError?.contains("Choose a new Browser profile") == true)
    }

    func testBrowserProfileConfigurationPersistsSelectedBrowserAndProfile() throws {
        let configuration = SourceConnectorConfiguration(
            localPath: "/Profiles/Default",
            browserKind: .brave,
            browserProfileName: "Default"
        )

        let decoded = try JSONDecoder().decode(
            SourceConnectorConfiguration.self,
            from: JSONEncoder().encode(configuration)
        )

        XCTAssertEqual(decoded.browserKind, .brave)
        XCTAssertEqual(decoded.browserProfileName, "Default")
        XCTAssertEqual(
            BrowserKind.allCases,
            [.safari, .chrome, .chromeCanary, .chromium, .genericChromium, .brave, .braveBeta, .braveNightly,
             .opera, .operaGX, .firefox, .firefoxDeveloperEdition, .firefoxNightly, .arc,
             .dia, .vivaldi, .edge, .edgeBeta, .edgeDev, .edgeCanary, .orion, .duckDuckGo, .torBrowser]
        )
        XCTAssertTrue(SourceConnectorKind.browserProfile.supportsMultipleConnections)
    }

    func testLegacyAutomaticallyCreatedSourcesAreClearedBeforeReload() async throws {
        let storeURL = try temporaryStoreURL()
        let record = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Apple Notes",
            configuration: SourceConnectorConfiguration()
        )
        let document = ConnectorDocument(
            connectorID: record.id,
            externalID: "legacy-note",
            title: "Old note",
            text: "This data was added before explicit connector consent.",
            sourceLabel: "Apple Notes"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(LegacySourceSnapshot(records: [record], documents: [document])).write(to: storeURL)

        let repository = LocalSourceRepository(fileURL: storeURL)
        let records = await repository.allRecords()
        let documentCount = await repository.documentCount(for: record.id)

        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(documentCount, 0)
    }

    @MainActor
    func testEveryConnectorShowsWhileLongRunningSyncContinues() async throws {
        for kind in SourceConnectorKind.userSelectableKinds {
            let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
            let coordinator = LocalSourceCoordinator(repository: repository, connectors: [DelayedConnector(kind: kind)])
            let store = SourceLibraryStore(repository: repository, coordinator: coordinator)

            store.addAndSync(kind: kind, displayName: kind.displayName, configuration: SourceConnectorConfiguration())
            try await Task.sleep(for: .milliseconds(40))

            XCTAssertEqual(store.records.first?.kind, kind)
            XCTAssertEqual(store.records.first?.status, .syncing)
        }
    }

    @MainActor
    func testSyncingOneConnectorDoesNotBlockAnotherConnector() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            connectors: [
                DelayedConnector(kind: .appleMail),
                DelayedConnector(kind: .calendar)
            ]
        )
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)

        store.addAndSync(kind: .appleMail, displayName: "Apple Mail", configuration: SourceConnectorConfiguration())
        store.addAndSync(kind: .calendar, displayName: "Apple Calendar", configuration: SourceConnectorConfiguration())
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(Set(store.records.map(\.kind)), [.appleMail, .calendar])
        XCTAssertTrue(store.isSyncing(kind: .appleMail))
        XCTAssertTrue(store.isSyncing(kind: .calendar))
    }

    @MainActor
    func testAutomaticRefreshFansOutEveryConnectorKindInParallel() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let probe = ConcurrentSyncProbe()
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            connectors: SourceConnectorKind.allCases.map { ConcurrentProbeConnector(kind: $0, probe: probe) }
        )
        var records: [ConnectorRecord] = []
        for kind in SourceConnectorKind.allCases {
            records.append(try await coordinator.create(kind: kind, displayName: kind.displayName, configuration: .init()))
        }
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)

        await store.refreshConnectedSourcesIfDue()

        let maximumConcurrency = await probe.maximumConcurrency()
        XCTAssertGreaterThan(maximumConcurrency, 1)
        for record in records {
            XCTAssertFalse(store.isSyncing(record))
            let savedRecord = await repository.record(id: record.id)
            XCTAssertEqual(savedRecord?.status, .ready)
        }
    }

    func testHungConnectorFailsAtTheConfiguredDeadline() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            syncTimeout: .milliseconds(20),
            connectors: [HangingConnector(kind: .calendar)]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Apple Calendar", configuration: .init())

        do {
            _ = try await coordinator.sync(id: record.id)
            XCTFail("Expected the sync deadline to fail")
        } catch let error as ConnectorError {
            XCTAssertEqual(error, SyncWatchdog.stalledError(after: .milliseconds(20)))
        }

        let savedRecord = await repository.record(id: record.id)
        XCTAssertEqual(savedRecord?.status, .failed)
        XCTAssertEqual(
            savedRecord?.lastError,
            SyncWatchdog.stalledError(after: .milliseconds(20)).localizedDescription
        )
        XCTAssertNil(savedRecord?.syncProgress)
    }

    @MainActor
    func testBrowserProfilesCreatesAndSyncsEachDetectedProfileOnlyOnce() async throws {
        let home = try makeTemporaryDirectory()
        let chromeRoot = home.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        try FileManager.default.createDirectory(at: chromeRoot.appendingPathComponent("Default"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: chromeRoot.appendingPathComponent("Profile 1"), withIntermediateDirectories: true)

        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [BrowserProfileTestConnector()])
        let store = SourceLibraryStore(
            repository: repository,
            coordinator: coordinator,
            browserProfileCatalog: BrowserProfileCatalog(homeURL: home)
        )

        store.connectInstalledBrowserProfiles()
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(store.records.count, 2)
        XCTAssertEqual(Set(store.records.map(\.displayName)), ["Chrome · Default", "Chrome · Profile 1"])
        XCTAssertTrue(store.records.allSatisfy { $0.status == .ready && $0.documentCount == 1 })

        store.connectInstalledBrowserProfiles()
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(store.records.count, 2)
    }

    @MainActor
    func testBrowserProfilesConnectsARecognizedGenericChromiumProfile() async throws {
        let home = try makeTemporaryDirectory()
        let profile = home.appendingPathComponent("Library/Application Support/Example Browser/User Data/Default", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data().write(to: profile.appendingPathComponent("History"))

        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [BrowserProfileTestConnector()])
        let store = SourceLibraryStore(
            repository: repository,
            coordinator: coordinator,
            browserProfileCatalog: BrowserProfileCatalog(homeURL: home)
        )

        store.connectInstalledBrowserProfiles()
        try await Task.sleep(for: .milliseconds(120))

        let record = try XCTUnwrap(store.records.first)
        XCTAssertEqual(record.configuration.browserKind, .genericChromium)
        XCTAssertEqual(record.configuration.browserDisplayName, "Example Browser")
        XCTAssertEqual(record.displayName, "Example Browser · Default")
    }

    @MainActor
    func testAutomaticRefreshSyncsConnectedReadySources() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [SingleDocumentConnector()])
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Standup",
            configuration: SourceConnectorConfiguration(localPath: "/tmp/standup.txt")
        )

        await store.refreshConnectedSourcesNow()

        let count = await repository.documentCount(for: record.id)
        let savedRecord = await repository.record(id: record.id)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(savedRecord?.status, .ready)
    }

    @MainActor
    func testAutomaticRefreshSkipsPausedSources() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [SingleDocumentConnector()])
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Standup",
            configuration: SourceConnectorConfiguration(localPath: "/tmp/standup.txt")
        )
        try await coordinator.pause(id: record.id)

        await store.refreshConnectedSourcesNow()

        let count = await repository.documentCount(for: record.id)
        let savedRecord = await repository.record(id: record.id)
        XCTAssertEqual(count, 0)
        XCTAssertEqual(savedRecord?.status, .paused)
    }

    @MainActor
    func testAuthorizationRetryResumesAnAlreadyConnectedSourceAfterPermissionChanges() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let connector = CountingConnector(kind: .messages)
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector])
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)
        var record = try await coordinator.create(
            kind: .messages,
            displayName: "Messages",
            configuration: SourceConnectorConfiguration()
        )
        record.status = .needsAuthorization
        record.lastError = "MacBrain needs Full Disk Access to read this local library."
        try await repository.save(record)

        await store.retryAuthorizationNeededSources()
        try await Task.sleep(for: .milliseconds(80))

        let savedRecord = await repository.record(id: record.id)
        let syncCount = await connector.syncCount()
        XCTAssertEqual(syncCount, 1)
        XCTAssertEqual(savedRecord?.status, .ready)
    }

    @MainActor
    func testResumeImmediatelyStartsASync() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let connector = CountingConnector(kind: .gitRepository)
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [connector])
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)
        let record = try await coordinator.create(
            kind: .gitRepository,
            displayName: "Repository",
            configuration: .init(localPath: "/tmp/repository")
        )
        try await coordinator.pause(id: record.id)

        store.resume(record)
        try await Task.sleep(for: .milliseconds(100))
        let syncCount = await connector.syncCount()
        let resumedRecord = await repository.record(id: record.id)

        XCTAssertEqual(syncCount, 1)
        XCTAssertEqual(resumedRecord?.status, .ready)
    }

    @MainActor
    func testAutomaticRefreshPublishesTheNextRefreshImmediately() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [SingleDocumentConnector()])
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)

        store.startAutomaticRefresh()
        defer { store.stopAutomaticRefresh() }

        let nextRefresh = try XCTUnwrap(store.nextAutomaticRefresh)
        XCTAssertGreaterThan(nextRefresh, .now)
        XCTAssertLessThan(nextRefresh.timeIntervalSinceNow, 301)
    }

    @MainActor
    func testAutomaticRefreshRecordsAConciseActivityEntry() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [SingleDocumentConnector()])
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)
        _ = try await coordinator.create(
            kind: .folder,
            displayName: "Standup",
            configuration: SourceConnectorConfiguration(localPath: "/tmp/standup.txt")
        )

        await store.refreshConnectedSourcesNow()

        XCTAssertEqual(store.syncActivity.first?.sourceName, "Standup")
        XCTAssertEqual(store.syncActivity.first?.state, .completed)
    }

    @MainActor
    func testAutomaticRefreshRecordsAuthorizationNeedInSyncActivity() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [DeniedNotesConnector()])
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)
        _ = try await coordinator.create(
            kind: .appleNotes,
            displayName: "Apple Notes",
            configuration: SourceConnectorConfiguration(accountName: "iCloud")
        )

        await store.refreshConnectedSourcesNow()

        XCTAssertEqual(store.syncActivity.first?.sourceName, "Apple Notes")
        XCTAssertEqual(store.syncActivity.first?.state, .needsAttention)
        XCTAssertEqual(store.syncActivity.first?.detail, "Authorization required")
    }

    func testSyncActivityGroupsEventsByConnectorWithNewestGroupFirst() {
        let notesID = UUID()
        let browserProfileID = UUID()
        let activities = [
            SourceSyncActivity(
                sourceID: notesID,
                sourceName: "Apple Notes",
                state: .completed,
                detail: "Background refresh complete · 18 items",
                timestamp: Date(timeIntervalSince1970: 10)
            ),
            SourceSyncActivity(
                sourceID: browserProfileID,
                sourceName: "Chrome · Default",
                state: .needsAttention,
                detail: "Refresh needs attention",
                timestamp: Date(timeIntervalSince1970: 20)
            ),
            SourceSyncActivity(
                sourceID: notesID,
                sourceName: "Apple Notes",
                state: .syncing,
                detail: "Background refresh started",
                timestamp: Date(timeIntervalSince1970: 5)
            )
        ]

        let groups = activities.groupedBySource()

        XCTAssertEqual(groups.map(\.sourceName), ["Chrome · Default", "Apple Notes"])
        XCTAssertEqual(groups[0].activities.count, 1)
        XCTAssertEqual(groups[1].activities.map(\.detail), [
            "Background refresh complete · 18 items",
            "Background refresh started"
        ])
    }

    func testPermissionDenialChangesConnectorHealthWithoutSavingContent() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [DeniedNotesConnector()])
        let record = try await coordinator.create(
            kind: .appleNotes,
            displayName: "Notes: iCloud / Work",
            configuration: SourceConnectorConfiguration(accountName: "iCloud", containerName: "Work")
        )

        do {
            _ = try await coordinator.sync(id: record.id)
            XCTFail("Expected permission error")
        } catch let error as ConnectorError {
            XCTAssertEqual(error, .permissionDenied("Automation permission denied."))
        }

        let saved = await repository.record(id: record.id)
        let storedCount = await repository.documentCount(for: record.id)
        XCTAssertEqual(saved?.status, .needsAuthorization)
        XCTAssertEqual(storedCount, 0)
    }

    func testNotesPartialRowsCreateOnlyValidDocuments() async throws {
        // The connector lists note identifiers per folder, then reads them a page at a time.
        let connector = AppleNotesConnector(scriptExecutor: SequencedAppleScriptExecutor(outputs: [
            "iCloud\u{1E}Work\u{1E}note-1\u{1F}note-2",
            "note-1\u{1E}Decision\u{1E}<b>Use local indexing</b>\u{1E}today\u{1D}incomplete",
        ]))
        let record = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Notes",
            configuration: SourceConnectorConfiguration(accountName: "iCloud", containerName: "Work")
        )

        let documents = try await connector.sync(record: record)

        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(documents[0].title, "Decision")
        XCTAssertEqual(documents[0].text, "Use local indexing")
    }

    func testNotesStoreTheModificationDateAsAUTCInstant() async throws {
        // The page script writes the date as `year month day seconds`, the
        // local wall-clock time, never as locale-dependent `date as text`.
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let connector = AppleNotesConnector(
            scriptExecutor: SequencedAppleScriptExecutor(outputs: [
                "iCloud\u{1E}Work\u{1E}note-summer\u{1F}note-winter\u{1F}note-legacy",
                [
                    "note-summer\u{1E}Summer\u{1E}Body\u{1E}2026 7 4 33245",
                    "note-winter\u{1E}Winter\u{1E}Body\u{1E}2026 12 18 33245",
                    "note-legacy\u{1E}Legacy\u{1E}Body\u{1E}Friday, 18 December 2026 at 9:14:05 AM",
                ].joined(separator: "\u{1D}"),
            ]),
            timeZone: london
        )
        let record = ConnectorRecord(kind: .appleNotes, displayName: "Notes", configuration: .init())

        let documents = try await connector.sync(record: record)
        let byID = Dictionary(uniqueKeysWithValues: documents.map { ($0.externalID, $0) })

        // 09:14:05 in London is 08:14:05Z under summer time, 09:14:05Z in winter.
        XCTAssertEqual(byID["note-summer"]?.metadata["modified"], "2026-07-04T08:14:05Z")
        XCTAssertEqual(byID["note-winter"]?.metadata["modified"], "2026-12-18T09:14:05Z")
        XCTAssertEqual(
            byID["note-winter"]?.modifiedAt,
            ConnectorMetadataDate.instant("2026-12-18T09:14:05Z")
        )
        // Text that is not the numeric form is not guessed at.
        XCTAssertEqual(byID["note-legacy"]?.metadata["modified"], "")
        XCTAssertNil(byID["note-legacy"]?.modifiedAt)
    }

    func testNotesReadDatesInTheZoneInForceAtEachSync() async throws {
        // The Mac moves from London to India while MacBrain runs.
        let zone = LockedTimeZone(try XCTUnwrap(TimeZone(identifier: "Europe/London")))
        let listing = "iCloud\u{1E}Work\u{1E}note-1"
        let page = "note-1\u{1E}Note\u{1E}Body\u{1E}2026 12 18 33245"
        let connector = AppleNotesConnector(
            scriptExecutor: SequencedAppleScriptExecutor(outputs: [listing, page, listing, page]),
            currentTimeZone: { zone.value }
        )
        let record = ConnectorRecord(kind: .appleNotes, displayName: "Notes", configuration: .init())

        let inLondon = try await connector.sync(record: record)
        zone.value = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let inIndia = try await connector.sync(record: record)

        XCTAssertEqual(inLondon.first?.metadata["modified"], "2026-12-18T09:14:05Z")
        XCTAssertEqual(inIndia.first?.metadata["modified"], "2026-12-18T03:44:05Z")
    }

    func testMailScriptReadsDatesInTheZoneInForceAtEachBatch() async throws {
        let zone = LockedTimeZone(.gmt)
        let connector = AppleMailConnector(
            scriptExecutor: FixedAppleScriptExecutor(
                output: "42\u{1E}Subject\u{1E}ana@example.com\u{1E}team@example.com\u{1E}Body\u{1E}2026 8 24 43200\u{1E}<m@example.com>"
            ),
            currentTimeZone: { zone.value }
        )
        let record = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: .init())

        let first = try await connector.sync(record: record).first
        zone.value = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let second = try await connector.sync(record: record).first

        XCTAssertEqual(first?.metadata["sentDate"], "2026-08-24T12:00:00Z")
        XCTAssertEqual(second?.metadata["sentDate"], "2026-08-24T03:00:00Z")
    }

    func testNotesPageScriptTakesTheDateApartWithoutAnotherAppleEvent() {
        let script = AppleNotesConnector.pageScript(noteIDs: ["note-1"])

        XCTAssertFalse(script.contains("modification date of sourceNote as text"))
        XCTAssertTrue(script.contains("on \(AppleScriptDateParts.handlerName)(dateValue)"))
        // One read each of name, body and modification date per note, as before.
        XCTAssertEqual(script.components(separatedBy: "of sourceNote").count - 1, 3)
    }

    func testMailScriptStoresTheSentDateAsAUTCInstant() async throws {
        let connector = AppleMailConnector(
            scriptExecutor: FixedAppleScriptExecutor(
                output: "42\u{1E}Launch decision\u{1E}ana@example.com\u{1E}team@example.com\u{1E}Ship phase two\u{1E}2026 8 24 43200\u{1E}<message@example.com>"
            ),
            timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        )
        let record = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: .init())

        let document = try await connector.sync(record: record).first

        XCTAssertEqual(document?.metadata["sentDate"], "2026-08-24T06:30:00Z")
        XCTAssertEqual(document?.createdAt, ConnectorMetadataDate.instant("2026-08-24T06:30:00Z"))
        XCTAssertEqual(document?.modifiedAt, document?.createdAt)
    }

    func testMailPreservesProvenanceMetadata() async throws {
        let connector = AppleMailConnector(scriptExecutor: FixedAppleScriptExecutor(
            output: "42\u{1E}Launch decision\u{1E}ana@example.com\u{1E}team@example.com\u{1E}Ship phase two\u{1E}2026-08-24\u{1E}<message@example.com>"
        ))
        let record = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: SourceConnectorConfiguration(containerName: "Inbox"))

        let document = try await connector.sync(record: record).first

        XCTAssertEqual(document?.metadata["sender"], "ana@example.com")
        XCTAssertEqual(document?.metadata["recipients"], "team@example.com")
        XCTAssertEqual(document?.metadata["threadID"], "<message@example.com>")
        XCTAssertEqual(document?.metadata["mailbox"], "Inbox")
    }

    func testMailInitialSyncReadsABoundedMessageRangeInsteadOfEnumeratingEveryMessage() async throws {
        let executor = CapturingAppleScriptExecutor(output: "")
        let connector = AppleMailConnector(scriptExecutor: executor)
        let record = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: .init())

        _ = try await connector.syncBatch(record: record)

        let script = await executor.lastScript()
        XCTAssertTrue(script.contains("with timeout of 60 seconds"))
        XCTAssertTrue(script.contains("set maximumMessages to 10"))
        XCTAssertTrue(script.contains("items startIndex thru endIndex of candidateMessages"))
        XCTAssertFalse(script.contains("every message of sourceMailbox"))
    }

    func testMailResumedHistoryInitializesItsMailboxStartIndex() async throws {
        let executor = CapturingAppleScriptExecutor(output: "")
        let connector = AppleMailConnector(scriptExecutor: executor)
        var record = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: .init())
        record.configuration.syncOffset = 50

        _ = try await connector.syncBatch(record: record)
        let script = await executor.lastScript()

        let firstStartIndex = try XCTUnwrap(script.range(of: "set startIndex"))
        let skipBranch = try XCTUnwrap(script.range(of: "if skippedMessages < batchOffset"))
        XCTAssertLessThan(firstStartIndex.lowerBound, skipBranch.lowerBound)
    }

    func testMailEmptyInitialBatchRemainsEligibleForHistoricalRetry() async throws {
        let connector = AppleMailConnector(scriptExecutor: FixedAppleScriptExecutor(output: ""))
        let record = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: .init())

        let batch = try await connector.syncBatch(record: record)

        XCTAssertFalse(batch.initialSyncCompleted)
        XCTAssertNil(batch.nextOffset)
    }

    func testMailZeroDocumentSourceRetriesHistoryAfterStaleCompletionMarker() async throws {
        let executor = CapturingAppleScriptExecutor(output: "")
        let connector = AppleMailConnector(scriptExecutor: executor)
        var record = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: .init())
        record.configuration.initialSyncCompleted = true
        record.lastSuccessfulSync = .now
        record.documentCount = 0

        let batch = try await connector.syncBatch(record: record)
        let script = await executor.lastScript()

        XCTAssertFalse(batch.initialSyncCompleted)
        XCTAssertTrue(script.contains("set shouldUseCutoff to false"))
    }

    func testGitConnectorIncludesBranchesFilesAuthorAndReferences() async throws {
        let directory = try makeTemporaryDirectory()
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("Sources", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("node_modules/package", isDirectory: true), withIntermediateDirectories: true)
        try Data("struct App { let local = true }".utf8).write(to: directory.appendingPathComponent("Sources/App.swift"))
        try Data("TOKEN=local-secret".utf8).write(to: directory.appendingPathComponent(".env"))
        try Data("dependency".utf8).write(to: directory.appendingPathComponent("node_modules/package/index.txt"))
        let runner = FixedGitRunner(
            branches: "main\nrelease\n",
            commits: "\u{1E}abc123\u{1F}Ava\u{1F}ava@example.com\u{1F}2026-08-24T10:00:00Z\u{1F}Fix issue #42\nSources/App.swift\nREADME.md\n",
            trackedFiles: "Sources/App.swift\0.env\0node_modules/package/index.txt\0"
        )
        let connector = GitRepositoryConnector(runner: runner)
        let record = ConnectorRecord(
            kind: .gitRepository,
            displayName: "MacBrain",
            configuration: SourceConnectorConfiguration(localPath: directory.path, commitRange: "main")
        )

        let documents = try await connector.sync(record: record)

        XCTAssertEqual(documents.count, 2)
        let commit = try XCTUnwrap(documents.first { $0.metadata["author"] == "Ava" })
        let file = try XCTUnwrap(documents.first {
            $0.metadata["tracked"] == "true" && $0.metadata["relativePath"] == "Sources/App.swift"
        })
        XCTAssertEqual(commit.metadata["branches"], "main, release")
        XCTAssertEqual(commit.metadata["references"], "issue #42")
        XCTAssertTrue(commit.metadata["changedFiles"]?.contains("App.swift") == true)
        XCTAssertEqual(file.metadata["relativePath"], "Sources/App.swift")
        XCTAssertTrue(file.text.contains("local = true"))
        XCTAssertFalse(documents.contains { $0.metadata["relativePath"] == ".env" })
        XCTAssertFalse(documents.contains { $0.metadata["relativePath"] == "node_modules/package/index.txt" })
    }

    func testGitCommitDatesAreStoredAsUTCInstants() async throws {
        let directory = try makeTemporaryDirectory()
        let runner = FixedGitRunner(
            branches: "main\n",
            commits: "\u{1E}abc123\u{1F}Ava\u{1F}ava@example.com\u{1F}2026-08-24T10:00:00+05:30\u{1F}Fix issue #42\nREADME.md\n",
            trackedFiles: ""
        )
        let record = ConnectorRecord(
            kind: .gitRepository,
            displayName: "MacBrain",
            configuration: SourceConnectorConfiguration(localPath: directory.path, commitRange: "main")
        )

        let documents = try await GitRepositoryConnector(runner: runner).sync(record: record)
        let commit = try XCTUnwrap(documents.first { $0.metadata["commit"] == "abc123" })

        XCTAssertEqual(commit.metadata["date"], "2026-08-24T04:30:00Z")
        XCTAssertEqual(commit.createdAt, ConnectorMetadataDate.instant("2026-08-24T04:30:00Z"))
        XCTAssertEqual(commit.modifiedAt, commit.createdAt)
        // The commit text keeps git's own wording with the author's offset.
        XCTAssertTrue(commit.text.contains("Date: 2026-08-24T10:00:00+05:30"))
    }

    func testRemovalDeletesRecordAndSearchableContent() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [SingleDocumentConnector()])
        let record = try await coordinator.create(kind: .folder, displayName: "Standup", configuration: SourceConnectorConfiguration(localPath: "/tmp/standup.txt"))
        _ = try await coordinator.sync(id: record.id)
        let matchesBeforeRemoval = await repository.search("decision")
        XCTAssertEqual(matchesBeforeRemoval.count, 1)

        try await coordinator.remove(id: record.id)

        let removedRecord = await repository.record(id: record.id)
        let matchesAfterRemoval = await repository.search("decision")
        XCTAssertNil(removedRecord)
        XCTAssertTrue(matchesAfterRemoval.isEmpty)
    }

    func testRemovingAnySourceDuringSyncDoesNotRestoreIt() async throws {
        for kind in SourceConnectorKind.userSelectableKinds {
            let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
            let coordinator = LocalSourceCoordinator(
                repository: repository,
                connectors: [DelayedConnector(kind: kind)]
            )
            let record = try await coordinator.create(
                kind: kind,
                displayName: kind.displayName,
                configuration: SourceConnectorConfiguration()
            )

            let syncTask = Task { try await coordinator.sync(id: record.id) }
            try await Task.sleep(for: .milliseconds(30))
            try await coordinator.remove(id: record.id)
            _ = try? await syncTask.value

            let removedRecord = await repository.record(id: record.id)
            XCTAssertNil(
                removedRecord,
                "\(kind.displayName) must remain deleted after an in-flight sync finishes."
            )
        }
    }

    func testPauseAndResumeWorkForEverySourceKind() async throws {
        for kind in SourceConnectorKind.userSelectableKinds {
            let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
            let coordinator = LocalSourceCoordinator(
                repository: repository,
                connectors: [DelayedConnector(kind: kind)]
            )
            let record = try await coordinator.create(
                kind: kind,
                displayName: kind.displayName,
                configuration: SourceConnectorConfiguration()
            )

            try await coordinator.pause(id: record.id)
            let pausedRecord = await repository.record(id: record.id)
            XCTAssertEqual(pausedRecord?.status, .paused)

            try await coordinator.resume(id: record.id)
            let resumedRecord = await repository.record(id: record.id)
            XCTAssertEqual(resumedRecord?.status, .syncing)
        }
    }

    @MainActor
    func testStoreDeleteWorksWhileSourceIsSyncing() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            connectors: [DelayedConnector(kind: .folder)]
        )
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator)
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Project",
            configuration: SourceConnectorConfiguration(localPath: "/tmp/project")
        )

        store.sync(record)
        try await Task.sleep(for: .milliseconds(30))
        store.delete(record)
        try await Task.sleep(for: .milliseconds(350))
        await store.reload()

        XCTAssertFalse(store.records.contains { $0.id == record.id })
    }

    func testPausedConnectorDoesNotSyncUntilResumed() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [SingleDocumentConnector()])
        let record = try await coordinator.create(kind: .folder, displayName: "Standup", configuration: SourceConnectorConfiguration(localPath: "/tmp/standup.txt"))

        try await coordinator.pause(id: record.id)
        let paused = try await coordinator.sync(id: record.id)
        let matchesWhilePaused = await repository.search("decision")
        XCTAssertEqual(paused.status, .paused)
        XCTAssertEqual(matchesWhilePaused.count, 0)

        try await coordinator.resume(id: record.id)
        _ = try await coordinator.sync(id: record.id)
        let matchesAfterResume = await repository.search("decision")
        XCTAssertEqual(matchesAfterResume.count, 1)
    }

    func testPausingDuringAnActiveSyncKeepsTheSourcePaused() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(
            repository: repository,
            connectors: [DelayedConnector(kind: .appleMail)]
        )
        let record = try await coordinator.create(
            kind: .appleMail,
            displayName: "Apple Mail",
            configuration: SourceConnectorConfiguration()
        )

        let syncTask = Task { try await coordinator.sync(id: record.id) }
        try await Task.sleep(for: .milliseconds(30))
        try await coordinator.pause(id: record.id)
        _ = try await syncTask.value

        let savedRecord = await repository.record(id: record.id)
        XCTAssertEqual(savedRecord?.status, .paused)
    }

    func testLocalKnowledgeResponderAnswersFromIndexedContent() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Architecture",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(
            record: record,
            documents: [ConnectorDocument(
                connectorID: record.id,
                externalID: "architecture",
                title: "Architecture decision",
                text: "Use only local retrieval for work context.",
                sourceLabel: "Transcript: architecture"
            )]
        )

        let response = try await LocalKnowledgeResponder(repository: repository).respond(to: "What did we decide about local retrieval?")

        XCTAssertTrue(response.contains("Architecture decision"))
        XCTAssertFalse(response.contains("Use only local retrieval for work context."), "Sources to open, not their text.")
        XCTAssertTrue(response.contains("[folder] Architecture decision"))
    }

    func testEveryConnectorKindIsAvailableForExplicitUserSelection() {
        XCTAssertEqual(Set(SourceConnectorKind.userSelectableKinds), Set(SourceConnectorKind.allCases))
    }

    func testMessagesConnectorPreservesConversationProvenance() async throws {
        let directory = try makeTemporaryDirectory()
        let fixture = try MessagesLibraryFixture(directory: directory)
        try fixture.addHandle(id: 1, "person@example.com")
        try fixture.addChat(id: 42, identifier: "chat-42", displayName: "Planning", handles: [1])
        try fixture.addMessage(chats: [42], handle: 1, text: "Decision: use local-only sources", date: 1_787_572_800)
        let connector = MessagesConnector(databaseURL: fixture.databaseURL)
        let record = ConnectorRecord(kind: .messages, displayName: "Messages", configuration: SourceConnectorConfiguration())

        let documents = try await connector.sync(record: record)

        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(documents[0].metadata["chat"], "chat-42")
        XCTAssertEqual(documents[0].metadata["senderOrHandle"], "person@example.com")
        XCTAssertTrue(documents[0].text.contains("person@example.com: Decision: use local-only sources"))
    }

    func testMessagesConnectorReportsPermissionNeededBeforeReadingAnUnreadableDatabase() async throws {
        let directory = try makeTemporaryDirectory()
        let databaseURL = directory.appendingPathComponent("chat.db")
        try Data().write(to: databaseURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: databaseURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path) }

        let connector = MessagesConnector(databaseURL: databaseURL)
        let record = ConnectorRecord(kind: .messages, displayName: "Messages", configuration: .init())

        do {
            _ = try await connector.scan(record: record)
            XCTFail("Expected a Full Disk Access error")
        } catch let error as ConnectorError {
            XCTAssertEqual(
                error,
                .permissionDenied("MacBrain needs Full Disk Access to read Messages. Enable it in System Settings, then retry this source.")
            )
        }
    }

    func testMessagesAuthorizationDeniedRequestsFullDiskAccess() {
        XCTAssertEqual(
            LocalSQLiteReader.connectorError(for: "Error: unable to open database: authorization denied"),
            .permissionDenied("MacBrain needs Full Disk Access to read this local library. Enable it in System Settings, then reauthorize.")
        )
    }

    func testAppleMailLocalStoreProbeReadsSchemaWithoutEmailRows() async throws {
        let databaseURL = URL(fileURLWithPath: "/tmp/Envelope Index")
        let probe = AppleMailLocalStoreProbe(
            reader: FixedSQLiteReader(output: "messages\nmailboxes\n"),
            databaseLocator: { databaseURL }
        )

        let result = try await probe.run()

        XCTAssertEqual(result.databaseURL, databaseURL)
        XCTAssertEqual(result.tableNames, ["messages", "mailboxes"])
    }

    func testAppleMailLocalStorePreservesHeadersAndBodyPreviewWithoutAttachments() async throws {
        let fixture = try MailStoreFixture(directory: try makeTemporaryDirectory())
        try fixture.addMailbox(id: 1, path: "INBOX")
        try fixture.addMessage(
            rowID: 900,
            subject: "Subject",
            sender: .init("sender@example.com", "Sender"),
            summary: "Body preview",
            messageIDHeader: "<mail@example.com>"
        )
        let databaseURL = fixture.databaseURL
        let connector = AppleMailLocalStoreConnector(databaseLocator: { databaseURL })
        // A leftover offset from the AppleScript connector must not skip any mail.
        var record = ConnectorRecord(kind: .appleMail, displayName: "Apple Mail", configuration: .init(syncOffset: 50))
        record.documentCount = 50

        let documents = try await connector.sync(record: record)
        let document = try XCTUnwrap(documents.first)

        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(document.title, "Subject")
        XCTAssertTrue(document.text.contains("From: Sender <sender@example.com>"))
        XCTAssertTrue(document.text.contains("Body preview"))
        XCTAssertEqual(document.metadata["sender"], "sender@example.com")
        XCTAssertFalse(document.text.localizedCaseInsensitiveContains("attachment"))
    }

    func testReminderDocumentIncludesPriority() {
        let document = RemindersConnector.document(
            connectorID: UUID(),
            identifier: "reminder-1",
            title: "Ship test",
            list: "Work",
            isCompleted: false,
            dueDate: nil,
            completionDate: nil,
            priority: 1,
            notes: "Do this first"
        )

        XCTAssertTrue(document.text.contains("Priority: High"))
        XCTAssertEqual(document.metadata["priority"], "high")
    }

    func testPhotoCollectionMembershipFormatsOnlyCollectionNames() {
        XCTAssertEqual(PhotoCollectionMembership.format(["Trips", "Aurora QA", "Trips"]), "Aurora QA, Trips")
        XCTAssertEqual(PhotoCollectionMembership.format([]), "No collection")
    }

    func testLocalSQLiteReaderReadsLargeBatchOutputInProcess() async throws {
        let databaseURL = try temporaryStoreURL()
        try Data().write(to: databaseURL)

        let output = try await LocalSQLiteReader().read(
            databaseURL: databaseURL,
            query: "SELECT replace(hex(zeroblob(131072)), '00', 'x');"
        )

        XCTAssertEqual(output.trimmingCharacters(in: .newlines).count, 131_072)
    }

    func testGitRunnerDrainsLargeOutputBeforeWaitingForExit() async throws {
        let directory = try makeTemporaryDirectory()
        let scriptURL = directory.appendingPathComponent("large-output")
        try Data("#!/bin/sh\nhead -c 131072 /dev/zero | tr '\\0' x\n".utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let output = try await GitRunner(executableURL: scriptURL).run(arguments: [], at: directory)

        XCTAssertEqual(output.count, 131_072)
    }

    func testAppleScriptAutomationDeniedRequestsPermissionWhenMacOSOmitsErrorText() {
        XCTAssertEqual(
            AppleScriptExecutor.connectorError(
                message: "macOS Automation request failed.",
                errorNumber: -1743
            ),
            .permissionDenied(
                "MacBrain needs Automation permission to read this source. Open System Settings and allow access, then reauthorize."
            )
        )
    }

    func testAppleScriptGenericAutomationFailureRequestsPermissionWhenMacOSOmitsDiagnostics() {
        XCTAssertEqual(
            AppleScriptExecutor.connectorError(
                message: "macOS Automation request failed.",
                errorNumber: nil
            ),
            .permissionDenied(
                "MacBrain needs Automation permission to read this source. Open System Settings and allow access, then reauthorize."
            )
        )
    }

    func testAppleScriptTimeoutRemainsRetryableWhenMailDoesNotRespond() {
        XCTAssertEqual(
            AppleScriptExecutor.connectorError(
                message: "Mail got an error: AppleEvent timed out.",
                errorNumber: -1712
            ),
            .failed(AppleScriptExecutor.applicationTimedOutMessage)
        )
    }

    func testRecoveryMigratesLegacyMailAutomationFailureToActionableAuthorizationState() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [EmptyConnector(kind: .appleMail)])
        var record = ConnectorRecord(
            kind: .appleMail,
            displayName: "Apple Mail",
            configuration: SourceConnectorConfiguration(),
            status: .failed,
            lastError: "macOS Automation request failed."
        )
        try await repository.save(record)

        await coordinator.recoverInterruptedSyncs()

        let savedRecord = await repository.record(id: record.id)
        record = try XCTUnwrap(savedRecord)
        XCTAssertEqual(record.status, .needsAuthorization)
        XCTAssertEqual(
            record.lastError,
            "MacBrain needs Automation permission to read this source. Open System Settings and allow access, then reauthorize."
        )
    }

    func testRecoveryMigratesTimedOutMailAutomationToActionableAuthorizationState() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [EmptyConnector(kind: .appleMail)])
        var record = ConnectorRecord(
            kind: .appleMail,
            displayName: "Apple Mail",
            configuration: SourceConnectorConfiguration(),
            status: .failed,
            lastError: "Mail got an error: AppleEvent timed out."
        )
        try await repository.save(record)

        await coordinator.recoverInterruptedSyncs()

        let savedRecord = await repository.record(id: record.id)
        record = try XCTUnwrap(savedRecord)
        XCTAssertEqual(record.status, .needsAuthorization)
    }

    func testBatchedSyncPersistsProgressAndMergesAllBatches() async throws {
        let repository = LocalSourceRepository(fileURL: try temporaryStoreURL())
        let coordinator = LocalSourceCoordinator(repository: repository, connectors: [TwoBatchConnector()])
        let record = try await coordinator.create(
            kind: .messages,
            displayName: "Messages",
            configuration: SourceConnectorConfiguration()
        )

        let completed = try await coordinator.sync(id: record.id)
        let count = await repository.documentCount(for: record.id)

        XCTAssertEqual(completed.status, .ready)
        XCTAssertEqual(count, 2)
        XCTAssertTrue(completed.configuration.initialSyncCompleted)
        XCTAssertNil(completed.configuration.syncOffset)
        XCTAssertNil(completed.syncProgress)
    }

    func testBooksConnectorPreservesTitleAndAuthor() async throws {
        let connector = BooksConnector(
            reader: FixedSQLiteReader(output: "book-1\u{1F}Local First\u{1F}Ada Lovelace\u{1F}/Books/local-first.epub\n"),
            databaseURL: try makeTemporaryDirectory().appendingPathComponent("Books.sqlite")
        )
        let record = ConnectorRecord(kind: .books, displayName: "Apple Books", configuration: SourceConnectorConfiguration())

        let documents = try await connector.sync(record: record)

        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(documents[0].title, "Local First")
        XCTAssertEqual(documents[0].metadata["author"], "Ada Lovelace")
    }

    func testBooksConnectorReadsAddedAndLastOpenedDatesWhenTheLibraryHasThem() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("BKLibrary.sqlite")
        let database = try FixtureSQLiteDatabase(url: url)
        // Core Data dates count seconds from 2001-01-01 UTC; 809308800 is 2026-08-25T00:00:00Z.
        try database.execute("""
            CREATE TABLE ZBKLIBRARYASSET (ZASSETID TEXT, ZTITLE TEXT, ZAUTHOR TEXT, ZPATH TEXT, ZCREATIONDATE REAL, ZLASTOPENDATE REAL);
            INSERT INTO ZBKLIBRARYASSET VALUES ('book-1', 'Local First', 'Ada', '/Books/a.epub', 809308800, 809395200.5);
            INSERT INTO ZBKLIBRARYASSET VALUES ('book-2', 'Never Opened', 'Ada', '/Books/b.epub', 809308800, 0);
            INSERT INTO ZBKLIBRARYASSET VALUES ('book-3', 'Undated', 'Ada', '/Books/c.epub', NULL, NULL);
            """)
        database.close()
        let record = ConnectorRecord(kind: .books, displayName: "Apple Books", configuration: SourceConnectorConfiguration())

        let documents = try await BooksConnector(databaseURL: url).sync(record: record)
        let byID = Dictionary(uniqueKeysWithValues: documents.map { ($0.externalID, $0) })

        XCTAssertEqual(byID["book-1"]?.metadata["added"], "2026-08-25T00:00:00Z")
        XCTAssertEqual(byID["book-1"]?.metadata["lastOpened"], "2026-08-26T00:00:00Z")
        XCTAssertEqual(byID["book-1"]?.createdAt, ConnectorMetadataDate.instant("2026-08-25T00:00:00Z"))
        XCTAssertEqual(byID["book-1"]?.modifiedAt, ConnectorMetadataDate.instant("2026-08-26T00:00:00Z"))
        // 0 means never opened: no date, and the book counts as changed when added.
        XCTAssertNil(byID["book-2"]?.metadata["lastOpened"])
        XCTAssertEqual(byID["book-2"]?.modifiedAt, ConnectorMetadataDate.instant("2026-08-25T00:00:00Z"))
        XCTAssertEqual(byID["book-3"]?.metadata, ["author": "Ada", "path": "/Books/c.epub"])
        XCTAssertNil(byID["book-3"]?.createdAt)
        XCTAssertNil(byID["book-3"]?.modifiedAt)
    }

    func testBooksConnectorSyncsALibraryWithoutDateColumns() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("BKLibrary.sqlite")
        let database = try FixtureSQLiteDatabase(url: url)
        try database.execute("""
            CREATE TABLE ZBKLIBRARYASSET (ZASSETID TEXT, ZTITLE TEXT, ZAUTHOR TEXT, ZPATH TEXT);
            INSERT INTO ZBKLIBRARYASSET VALUES ('book-1', 'Local First', 'Ada', '/Books/a.epub');
            """)
        database.close()
        let record = ConnectorRecord(kind: .books, displayName: "Apple Books", configuration: SourceConnectorConfiguration())

        let documents = try await BooksConnector(databaseURL: url).sync(record: record)

        XCTAssertEqual(documents.map(\.title), ["Local First"])
        XCTAssertEqual(documents.first?.metadata, ["author": "Ada", "path": "/Books/a.epub"])
        XCTAssertNil(documents.first?.createdAt)
    }

    func testBooksConnectorReportsMissingLocalLibraryAsUnavailable() async throws {
        let connector = BooksConnector(
            reader: FixedSQLiteReader(output: ""),
            libraryLocator: { .missing }
        )
        let record = ConnectorRecord(kind: .books, displayName: "Apple Books", configuration: SourceConnectorConfiguration())

        do {
            _ = try await connector.sync(record: record)
            XCTFail("A missing Books library must not sync as an empty source")
        } catch let error as ConnectorError {
            guard case .sourceUnavailable(let message) = error else {
                return XCTFail("Expected sourceUnavailable, got \(error)")
            }
            XCTAssertTrue(message.contains("no local library"))
        }
    }

    func testBooksConnectorReportsProtectedLibraryAsPermissionDenied() async throws {
        let connector = BooksConnector(
            reader: FixedSQLiteReader(output: ""),
            libraryLocator: { .permissionDenied }
        )
        let record = ConnectorRecord(kind: .books, displayName: "Apple Books", configuration: SourceConnectorConfiguration())

        do {
            _ = try await connector.sync(record: record)
            XCTFail("A protected Books library must not sync as an empty source")
        } catch let error as ConnectorError {
            XCTAssertEqual(
                error,
                .permissionDenied("MacBrain needs Full Disk Access to read your Apple Books library. Enable it in System Settings, then reauthorize.")
            )
        }
    }

    func testBooksConnectorSyncsAnExistingLibraryWithNoBooksAsEmpty() async throws {
        let connector = BooksConnector(
            reader: FixedSQLiteReader(output: ""),
            libraryLocator: { .found(URL(fileURLWithPath: "/tmp/BKLibrary-fixture.sqlite")) }
        )
        let record = ConnectorRecord(kind: .books, displayName: "Apple Books", configuration: SourceConnectorConfiguration())

        let documents = try await connector.sync(record: record)

        XCTAssertTrue(documents.isEmpty)
    }

    func testBooksLibraryLocatorDistinguishesFoundMissingAndProtectedLibraries() throws {
        let home = try LocalLibraryFixture.temporaryDirectory()
        defer { LocalLibraryFixture.remove(home) }
        XCTAssertEqual(BooksLibraryLocator.locate(home: home), .missing)

        let libraryFolder = home.appending(path: "Library/Containers/com.apple.iBooksX/Data/Documents/BKLibrary")
        try FileManager.default.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
        XCTAssertEqual(BooksLibraryLocator.locate(home: home), .missing)

        for name in ["BKLibrary-1-091020131601.sqlite", "BKLibrary-1-091020131601.sqlite-wal", "Unrelated.sqlite"] {
            try Data().write(to: libraryFolder.appending(path: name))
        }
        XCTAssertEqual(
            BooksLibraryLocator.locate(home: home),
            .found(libraryFolder.appending(path: "BKLibrary-1-091020131601.sqlite"))
        )

        try LocalLibraryFixture.revokeAccess(to: libraryFolder)
        XCTAssertEqual(BooksLibraryLocator.locate(home: home), .permissionDenied)
    }

    func testBooksLibraryLocatorPicksTheMostRecentlyWrittenLibrary() throws {
        let home = try LocalLibraryFixture.temporaryDirectory()
        defer { LocalLibraryFixture.remove(home) }
        let libraryFolder = home.appending(path: "Library/Containers/com.apple.iBooksX/Data/Documents/BKLibrary")
        try FileManager.default.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        func write(_ name: String, modified: Date) throws {
            let url = libraryFolder.appending(path: name)
            try Data("fixture".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        // The name that sorts first is the stale library of an earlier version.
        try write("BKLibrary-1-091020131601.sqlite", modified: now.addingTimeInterval(-86_400 * 400))
        try write("BKLibrary-1-250101120000.sqlite", modified: now)
        try write("BKLibrary-1-150101120000.sqlite", modified: now.addingTimeInterval(-86_400 * 30))

        XCTAssertEqual(
            BooksLibraryLocator.locate(home: home),
            .found(libraryFolder.appending(path: "BKLibrary-1-250101120000.sqlite"))
        )

        // Recent writes may only have reached a library's write-ahead log.
        try write("BKLibrary-1-150101120000.sqlite-wal", modified: now.addingTimeInterval(60))
        XCTAssertEqual(
            BooksLibraryLocator.locate(home: home),
            .found(libraryFolder.appending(path: "BKLibrary-1-150101120000.sqlite"))
        )

        // Equal dates fall back to the first name, so the choice is stable.
        for name in ["BKLibrary-1-091020131601.sqlite", "BKLibrary-1-250101120000.sqlite", "BKLibrary-1-150101120000.sqlite", "BKLibrary-1-150101120000.sqlite-wal"] {
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: libraryFolder.appending(path: name).path)
        }
        XCTAssertEqual(
            BooksLibraryLocator.locate(home: home),
            .found(libraryFolder.appending(path: "BKLibrary-1-091020131601.sqlite"))
        )
    }

    func testNotesAndMailAutomationScriptsAreBuiltBeforeRequestingPermission() async throws {
        let executor = ScriptConstructionExecutor()
        let notes = AppleNotesConnector(scriptExecutor: executor)
        let mail = AppleMailConnector(scriptExecutor: executor)
        let notesRecord = ConnectorRecord(kind: .appleNotes, displayName: "Apple Notes", configuration: SourceConnectorConfiguration())
        let mailRecord = ConnectorRecord(kind: .appleMail, displayName: "Apple Mail", configuration: SourceConnectorConfiguration())

        do {
            _ = try await notes.sync(record: notesRecord)
        } catch {
            XCTFail("Notes script could not be built: \(error)")
        }
        do {
            _ = try await mail.sync(record: mailRecord)
        } catch {
            XCTFail("Mail script could not be built: \(error)")
        }
    }

    func testContactsFetchIncludesEveryNameFieldUsedByTheFormatter() {
        XCTAssertTrue(ContactsConnector.requiredKeyNames.contains(CNContactGivenNameKey))
        XCTAssertTrue(ContactsConnector.requiredKeyNames.contains(CNContactMiddleNameKey))
        XCTAssertTrue(ContactsConnector.requiredKeyNames.contains(CNContactFamilyNameKey))
        XCTAssertTrue(ContactsConnector.requiredKeyNames.contains(CNContactNicknameKey))
    }

    func testContactsBuildsDisplayNameWithoutContactFormatter() {
        XCTAssertEqual(
            ContactsConnector.displayName(
                givenName: "Ada", middleName: "Lovelace", familyName: "Byron", nickname: "Countess"
            ),
            "Ada Lovelace Byron"
        )
        XCTAssertEqual(
            ContactsConnector.displayName(givenName: "", middleName: "", familyName: "", nickname: "Countess"),
            "Countess"
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func temporaryStoreURL() throws -> URL {
        try makeTemporaryDirectory().appendingPathComponent("sources.json")
    }
}

/// A time zone a test changes while a connector reads it.
private final class LockedTimeZone: @unchecked Sendable {
    private let lock = NSLock()
    private var zone: TimeZone

    init(_ zone: TimeZone) { self.zone = zone }

    var value: TimeZone {
        get { lock.withLock { zone } }
        set { lock.withLock { zone = newValue } }
    }
}

private struct FixedAppleScriptExecutor: AppleScriptExecuting {
    let output: String
    func execute(_ source: String) async throws -> String { output }
}

/// Returns its outputs in order, one per script executed.
private actor SequencedAppleScriptExecutor: AppleScriptExecuting {
    private var outputs: [String]

    init(outputs: [String]) {
        self.outputs = outputs
    }

    func execute(_ source: String) async throws -> String {
        outputs.isEmpty ? "" : outputs.removeFirst()
    }
}

private actor CapturingAppleScriptExecutor: AppleScriptExecuting {
    let output: String
    private var script = ""

    init(output: String) {
        self.output = output
    }

    func execute(_ source: String) async throws -> String {
        script = source
        return output
    }

    func lastScript() -> String { script }
}

private struct LegacySourceSnapshot: Codable {
    let records: [ConnectorRecord]
    let documents: [ConnectorDocument]
}

private struct DelayedConnector: SourceConnector {
    let kind: SourceConnectorKind

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await Task.sleep(for: .milliseconds(300))
        return []
    }
}

private actor ConcurrentSyncProbe {
    private var active = 0
    private var maximum = 0

    func begin() {
        active += 1
        maximum = max(maximum, active)
    }

    func end() { active -= 1 }
    func maximumConcurrency() -> Int { maximum }
}

private struct ConcurrentProbeConnector: SourceConnector {
    let kind: SourceConnectorKind
    let probe: ConcurrentSyncProbe

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        await probe.begin()
        defer { Task { await probe.end() } }
        try await Task.sleep(for: .milliseconds(100))
        return []
    }
}

private struct HangingConnector: SourceConnector {
    let kind: SourceConnectorKind

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await Task.sleep(for: .seconds(60))
        return []
    }
}

private actor SnapshotConnector: SourceConnector {
    let kind: SourceConnectorKind
    private var documents: [ConnectorDocument] = []

    init(kind: SourceConnectorKind) {
        self.kind = kind
    }

    func setDocuments(_ documents: [ConnectorDocument]) { self.documents = documents }
    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] { documents }
}

private actor CountingConnector: SourceConnector {
    let kind: SourceConnectorKind
    private var count = 0

    init(kind: SourceConnectorKind) {
        self.kind = kind
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        count += 1
        return []
    }

    func syncCount() -> Int { count }
}

private struct DeniedNotesConnector: SourceConnector {
    let kind: SourceConnectorKind = .appleNotes
    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        throw ConnectorError.permissionDenied("Automation permission denied.")
    }
}

private struct SingleDocumentConnector: SourceConnector {
    let kind: SourceConnectorKind = .folder
    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        [ConnectorDocument(connectorID: record.id, externalID: "decision", title: "Decision", text: "Use local indexing", sourceLabel: "Folder")]
    }
}

private struct BrowserProfileTestConnector: SourceConnector {
    let kind: SourceConnectorKind = .browserProfile

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        [ConnectorDocument(
            connectorID: record.id,
            externalID: record.configuration.localPath ?? record.id.uuidString,
            title: record.displayName,
            text: "Browser profile",
            sourceLabel: "Browser"
        )]
    }
}

private struct FixedGitRunner: GitRunning {
    let branches: String
    let commits: String
    let trackedFiles: String

    func run(arguments: [String], at repositoryURL: URL) async throws -> String {
        if arguments.first == "branch" { return branches }
        if arguments.first == "ls-files" { return trackedFiles }
        return commits
    }
}

private struct EmptyConnector: SourceConnector {
    let kind: SourceConnectorKind
    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] { [] }
}

private struct FixedSQLiteReader: LocalSQLiteReading {
    let output: String
    func read(databaseURL: URL, query: String) async throws -> String { output }
}

private struct TwoBatchConnector: BatchedSourceConnector {
    let kind: SourceConnectorKind = .messages

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await syncBatch(record: record).documents
    }

    func syncBatch(record: ConnectorRecord) async throws -> ConnectorSyncBatch {
        let offset = record.configuration.syncOffset ?? 0
        let document = ConnectorDocument(
            connectorID: record.id,
            externalID: "message-\(offset)",
            title: "Message \(offset)",
            text: "Local message",
            sourceLabel: "Messages"
        )
        return ConnectorSyncBatch(
            documents: [document],
            nextOffset: offset == 0 ? 1 : nil,
            initialSyncCompleted: offset != 0,
            progressDescription: "Indexed batch \(offset + 1)"
        )
    }
}

private struct ScriptConstructionExecutor: AppleScriptExecuting {
    func execute(_ source: String) async throws -> String {
        guard source.contains("tell application"), source.contains("on scrub") else {
            throw ConnectorError.failed("AppleScript source was not built.")
        }
        return ""
    }
}
