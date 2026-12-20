import Foundation
import Testing
@testable import NotchBrain

struct SyncWatchdogTests {
    // MARK: Verdict

    @Test
    func verdictWaitsUntilTheStallDeadlineWhileBeatsAreRecent() {
        let start = ContinuousClock.now
        let verdict = SyncWatchdog.verdict(
            now: start.advanced(by: .seconds(100)),
            lastBeat: start.advanced(by: .seconds(90)),
            stallTimeout: .seconds(120),
            deadline: start.advanced(by: .seconds(7_200))
        )

        #expect(verdict == .wait(until: start.advanced(by: .seconds(210))))
    }

    @Test
    func verdictIsStalledOnceTheStallTimeoutPassesWithoutABeat() {
        let start = ContinuousClock.now
        let verdict = SyncWatchdog.verdict(
            now: start.advanced(by: .seconds(1_320)),
            lastBeat: start.advanced(by: .seconds(1_200)),
            stallTimeout: .seconds(120),
            deadline: start.advanced(by: .seconds(7_200))
        )

        #expect(verdict == .stalled)
    }

    @Test
    func verdictEnforcesTheOverallLimitEvenWhileBeatsContinue() {
        let start = ContinuousClock.now
        let beating = SyncWatchdog.verdict(
            now: start.advanced(by: .seconds(7_200)),
            lastBeat: start.advanced(by: .seconds(7_199)),
            stallTimeout: .seconds(120),
            deadline: start.advanced(by: .seconds(7_200))
        )
        let approaching = SyncWatchdog.verdict(
            now: start.advanced(by: .seconds(7_150)),
            lastBeat: start.advanced(by: .seconds(7_149)),
            stallTimeout: .seconds(120),
            deadline: start.advanced(by: .seconds(7_200))
        )

        #expect(beating == .exceededLimit)
        #expect(approaching == .wait(until: start.advanced(by: .seconds(7_200))))
    }

    @Test
    func failureMessagesNameTheConfiguredDurations() {
        #expect(
            SyncWatchdog.stalledError(after: .seconds(120))
                == .failed("The source sync stopped making progress for 2 minutes.")
        )
        #expect(
            SyncWatchdog.exceededLimitError(limit: .seconds(7_200))
                == .failed("The source sync was stopped after running for 2 hours.")
        )
    }

    // MARK: Coordinator

    @Test(.timeLimit(.minutes(1)))
    func aSyncThatKeepsBeatingOutlivesTheStallTimeout() async throws {
        let fixture = try WatchdogFixture()
        // Runs for two and a half stall windows. Only heartbeats can carry it past the first.
        let connector = BeatingConnector(beatInterval: .milliseconds(100), beatCount: 25)
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            syncTimeout: .seconds(1),
            connectors: [connector]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        let synced = try await coordinator.sync(id: record.id)

        #expect(synced.status == .ready)
        #expect(synced.documentCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSyncThatGoesQuietFailsAndIsCancelled() async throws {
        let fixture = try WatchdogFixture()
        let connector = QuietAfterBeatsConnector(beatCount: 3)
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            syncTimeout: .milliseconds(200),
            connectors: [connector]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        await #expect(throws: SyncWatchdog.stalledError(after: .milliseconds(200))) {
            try await coordinator.sync(id: record.id)
        }

        let saved = try #require(await fixture.repository.record(id: record.id))
        #expect(saved.status == .failed)
        #expect(saved.lastError == SyncWatchdog.stalledError(after: .milliseconds(200)).localizedDescription)
        await connector.waitUntilCancelled()
        #expect(await fixture.repository.verifiedIndexHealth(for: record.id) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSyncThatBeatsForeverIsStoppedAtTheOverallLimit() async throws {
        let fixture = try WatchdogFixture()
        let connector = BeatingConnector(beatInterval: .milliseconds(20), beatCount: .max)
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            syncTimeout: .seconds(30),
            maximumSyncDuration: .milliseconds(300),
            connectors: [connector]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        await #expect(throws: SyncWatchdog.exceededLimitError(limit: .milliseconds(300))) {
            try await coordinator.sync(id: record.id)
        }
        #expect(await fixture.repository.record(id: record.id)?.status == .failed)
    }

    @Test(.timeLimit(.minutes(1)))
    func scanProgressIsVisibleWhileSyncingAndClearedOnCommit() async throws {
        let fixture = try WatchdogFixture()
        let connector = GatedProgressScanConnector()
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Code",
            configuration: .init(localPath: "/tmp/code")
        )

        let sync = Task { try await coordinator.sync(id: record.id) }
        await connector.waitUntilProgressReported()
        var visibleProgress: String?
        while visibleProgress == nil {
            visibleProgress = await coordinator.records().first?.syncProgress
            try await Task.sleep(for: .milliseconds(20))
        }
        await connector.finish()
        let synced = try await sync.value

        #expect(visibleProgress == "Reading files · 12 of 40")
        #expect(synced.status == .ready)
        #expect(synced.syncProgress == nil)
        #expect(await fixture.repository.record(id: record.id)?.syncProgress == nil)
    }

    @Test
    func progressIsOnlyRecordedForASourceThatIsSyncing() async throws {
        let fixture = try WatchdogFixture()
        let syncing = ConnectorRecord(kind: .folder, displayName: "Syncing", configuration: .init(), status: .syncing)
        let ready = ConnectorRecord(kind: .folder, displayName: "Ready", configuration: .init(), status: .ready)
        try await fixture.repository.save(syncing)
        try await fixture.repository.save(ready)

        await fixture.repository.updateSyncProgress(id: syncing.id, to: "Reading files · 1 of 2")
        await fixture.repository.updateSyncProgress(id: ready.id, to: "Reading files · 1 of 2")

        #expect(await fixture.repository.record(id: syncing.id)?.syncProgress == "Reading files · 1 of 2")
        #expect(await fixture.repository.record(id: ready.id)?.syncProgress == nil)
    }

    @Test
    func aFailedCommitKeepsThePreviousFingerprintsSoTheNextScanRereadsEveryFile() async throws {
        let fixture = try WatchdogFixture()
        // The document belongs to another source, which the commit rejects.
        let connector = FixedScanConnector(result: FileBackedSyncResult(
            changedDocuments: [
                ConnectorDocument(
                    connectorID: UUID(),
                    externalID: "/tmp/code/a.md",
                    title: "A",
                    text: "UNCOMMITTED-CONTENT",
                    sourceLabel: "Folder: Code"
                )
            ],
            presentExternalIDs: ["/tmp/code/a.md"],
            fingerprints: [
                "/tmp/code/a.md": FileFingerprint(
                    byteCount: 19,
                    modifiedAt: nil,
                    documentExternalIDs: ["/tmp/code/a.md"]
                )
            ]
        ))
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        let record = try await coordinator.create(
            kind: .folder,
            displayName: "Code",
            configuration: .init(localPath: "/tmp/code")
        )

        await #expect(throws: ConnectorError.self) {
            try await coordinator.sync(id: record.id)
        }

        let saved = try #require(await fixture.repository.record(id: record.id))
        #expect(saved.status == .failed)
        #expect(saved.configuration.fileFingerprints.isEmpty)
        #expect(saved.configuration.initialSyncCompleted == false)
        #expect(saved.lastSuccessfulSync == nil)
        #expect(await fixture.repository.verifiedIndexHealth(for: record.id) == nil)
        #expect(try await fixture.database.searchChunks(matching: "UNCOMMITTED-CONTENT").isEmpty)
    }

    // MARK: Backoff

    @Test
    func backoffDoublesFromFiveMinutesAndCapsAtTwoHours() {
        let delays = (1...8).map { SyncRetryBackoff.delay(afterConsecutiveFailures: $0) }

        #expect(delays == [300, 600, 1_200, 2_400, 4_800, 7_200, 7_200, 7_200])
        #expect(SyncRetryBackoff.delay(afterConsecutiveFailures: 0) == 0)
        #expect(SyncRetryBackoff.delay(afterConsecutiveFailures: 10_000) == 7_200)
    }

    @Test
    func backoffAppliesOnlyToFailedSourcesThatNeverSynced() {
        let failedAt = Date(timeIntervalSince1970: 1_780_000_000)
        let neverSynced = ConnectorRecord(
            kind: .folder,
            displayName: "Code",
            configuration: .init(),
            status: .failed,
            consecutiveSyncFailures: 3,
            lastSyncFailure: failedAt
        )
        var syncedBefore = neverSynced
        syncedBefore.lastSuccessfulSync = failedAt.addingTimeInterval(-86_400)
        var legacyFailure = neverSynced
        legacyFailure.consecutiveSyncFailures = nil
        legacyFailure.lastSyncFailure = nil

        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: neverSynced) == failedAt.addingTimeInterval(1_200))
        #expect(!SyncRetryBackoff.allowsAutomaticRetry(of: neverSynced, at: failedAt.addingTimeInterval(1_199)))
        #expect(SyncRetryBackoff.allowsAutomaticRetry(of: neverSynced, at: failedAt.addingTimeInterval(1_200)))
        #expect(SyncRetryBackoff.allowsAutomaticRetry(of: neverSynced, at: failedAt.addingTimeInterval(-60)))
        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: syncedBefore) == nil)
        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: legacyFailure) == nil)
    }

    @Test
    func schedulerSkipsABackingOffSourceUntilItsRetryTime() async throws {
        let failedAt = Date(timeIntervalSince1970: 1_780_000_000)
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Code",
            configuration: .init(),
            status: .failed,
            consecutiveSyncFailures: 2,
            lastSyncFailure: failedAt
        )
        let refreshes = RefreshCounter()
        let scheduler = ConnectorRefreshScheduler(
            loadCandidates: { [record] },
            refresh: { record in
                await refreshes.increment()
                return record
            }
        )

        // Second failure: the next retry is 10 minutes out, so the 5 minute tick is skipped.
        await scheduler.runDueRefresh(referenceDate: failedAt.addingTimeInterval(300))
        #expect(await refreshes.count == 0)

        await scheduler.runDueRefresh(referenceDate: failedAt.addingTimeInterval(600))
        #expect(await refreshes.count == 1)
    }

    @Test
    func consecutiveFailuresAreCountedAndClearedByASuccess() async throws {
        let fixture = try WatchdogFixture()
        let connector = FailingThenSucceedingConnector(failures: 2)
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        _ = try? await coordinator.sync(id: record.id)
        let afterFirst = try #require(await fixture.repository.record(id: record.id))
        _ = try? await coordinator.sync(id: record.id)
        let afterSecond = try #require(await fixture.repository.record(id: record.id))
        let synced = try await coordinator.sync(id: record.id)

        #expect(afterFirst.status == .failed)
        #expect(afterFirst.consecutiveSyncFailures == 1)
        #expect(afterFirst.lastSyncFailure != nil)
        #expect(afterSecond.consecutiveSyncFailures == 2)
        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: afterSecond)
            == afterSecond.lastSyncFailure?.addingTimeInterval(600))
        #expect(synced.status == .ready)
        #expect(synced.consecutiveSyncFailures == nil)
        #expect(synced.lastSyncFailure == nil)
    }

    @Test
    func aPermissionDenialIsNotCountedAsAFailure() async throws {
        let fixture = try WatchdogFixture()
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            connectors: [PermissionDeniedConnector()]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        _ = try? await coordinator.sync(id: record.id)

        let saved = try #require(await fixture.repository.record(id: record.id))
        #expect(saved.status == .needsAuthorization)
        #expect(saved.consecutiveSyncFailures == nil)
    }

    @Test
    func launchRecoveryRetriesAFailedSourceUnlessItIsBackingOff() async throws {
        let fixture = try WatchdogFixture()
        let connector = FailingThenSucceedingConnector(failures: 0)
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        let due = ConnectorRecord(
            kind: .calendar,
            displayName: "Due",
            configuration: .init(),
            status: .failed,
            lastError: "The source sync stopped making progress for 2 minutes.",
            consecutiveSyncFailures: 1,
            lastSyncFailure: .now.addingTimeInterval(-301)
        )
        try await fixture.repository.save(due)

        await coordinator.recoverInterruptedSyncs()

        #expect(await connector.syncCount == 1)
        #expect(await fixture.repository.record(id: due.id)?.status == .ready)
    }

    @Test
    func launchRecoveryLeavesABackingOffSourceAlone() async throws {
        let fixture = try WatchdogFixture()
        let connector = FailingThenSucceedingConnector(failures: 0)
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        let backingOff = ConnectorRecord(
            kind: .calendar,
            displayName: "Backing off",
            configuration: .init(),
            status: .failed,
            lastError: "The source sync stopped making progress for 2 minutes.",
            consecutiveSyncFailures: 4,
            lastSyncFailure: .now.addingTimeInterval(-600)
        )
        try await fixture.repository.save(backingOff)

        await coordinator.recoverInterruptedSyncs()

        #expect(await connector.syncCount == 0)
        #expect(await fixture.repository.record(id: backingOff.id)?.status == .failed)
    }

    @Test
    func recordsWrittenBeforeFailureTrackingStillDecode() throws {
        let legacyJSON = """
            {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","kind":"folder","displayName":"Code",
             "configuration":{"initialSyncCompleted":false,"excludedRelativePaths":[],"fileFingerprints":{}},
             "status":"failed","documentCount":0,"lastError":"The source sync timed out after 2 minutes."}
            """

        let record = try JSONDecoder().decode(ConnectorRecord.self, from: Data(legacyJSON.utf8))

        #expect(record.status == .failed)
        #expect(record.consecutiveSyncFailures == nil)
        #expect(SyncRetryBackoff.allowsAutomaticRetry(of: record, at: .now))
    }
}

private struct WatchdogFixture {
    let database: NotchBrainDatabase
    let repository: LocalSourceRepository

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "notchbrain-watchdog-tests-" + UUID().uuidString,
            isDirectory: true
        )
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        self.database = database
        repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
    }
}

private struct BeatingConnector: SourceConnector {
    let kind: SourceConnectorKind = .calendar
    let beatInterval: Duration
    let beatCount: Int

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        var beats = 0
        while beats < beatCount {
            try await Task.sleep(for: beatInterval)
            SyncHeartbeat.beat()
            beats += 1
        }
        return [
            ConnectorDocument(
                connectorID: record.id,
                externalID: "event",
                title: "Event",
                text: "Planning review",
                sourceLabel: "Calendar"
            )
        ]
    }
}

private actor QuietAfterBeatsConnector: SourceConnector {
    nonisolated let kind: SourceConnectorKind = .calendar
    private let beatCount: Int
    private var wasCancelled = false
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []

    init(beatCount: Int) {
        self.beatCount = beatCount
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        for _ in 0..<beatCount {
            SyncHeartbeat.beat()
        }
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            wasCancelled = true
            cancellationWaiters.forEach { $0.resume() }
            cancellationWaiters.removeAll()
            throw error
        }
        return []
    }

    func waitUntilCancelled() async {
        if wasCancelled { return }
        await withCheckedContinuation { cancellationWaiters.append($0) }
    }
}

private actor GatedProgressScanConnector: FileBackedSourceConnector {
    nonisolated let kind: SourceConnectorKind = .folder
    private var hasReported = false
    private var isFinished = false
    private var reportWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await scan(record: record).changedDocuments
    }

    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult {
        SyncHeartbeat.beat(SyncProgress(activity: "Reading files", completed: 12, total: 40))
        hasReported = true
        reportWaiters.forEach { $0.resume() }
        reportWaiters.removeAll()
        if !isFinished {
            await withCheckedContinuation { finishWaiters.append($0) }
        }
        return FileBackedSyncResult(changedDocuments: [], presentExternalIDs: [], fingerprints: [:])
    }

    func waitUntilProgressReported() async {
        if hasReported { return }
        await withCheckedContinuation { reportWaiters.append($0) }
    }

    func finish() {
        isFinished = true
        finishWaiters.forEach { $0.resume() }
        finishWaiters.removeAll()
    }
}

private struct FixedScanConnector: FileBackedSourceConnector {
    let kind: SourceConnectorKind = .folder
    let result: FileBackedSyncResult

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] { result.changedDocuments }
    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult { result }
}

private actor FailingThenSucceedingConnector: SourceConnector {
    nonisolated let kind: SourceConnectorKind = .calendar
    private var remainingFailures: Int
    private(set) var syncCount = 0

    init(failures: Int) {
        remainingFailures = failures
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        syncCount += 1
        if remainingFailures > 0 {
            remainingFailures -= 1
            throw ConnectorError.failed("Controlled sync failure")
        }
        return []
    }
}

private struct PermissionDeniedConnector: SourceConnector {
    let kind: SourceConnectorKind = .calendar

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        throw ConnectorError.permissionDenied("Calendar permission denied.")
    }
}

private actor RefreshCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
