import Foundation
import Testing
@testable import NotchBrain

struct SyncWatchdogTests {
    // MARK: Verdict

    @Test
    func verdictWaitsUntilTheStallDeadlineWhileBeatsAreRecent() {
        let verdict = SyncWatchdog.verdict(
            now: .seconds(100),
            lastBeat: .seconds(90),
            stallTimeout: .seconds(120),
            deadline: .seconds(7_200)
        )

        #expect(verdict == .wait(until: .seconds(210)))
    }

    @Test
    func verdictIsStalledOnceTheStallTimeoutPassesWithoutABeat() {
        let verdict = SyncWatchdog.verdict(
            now: .seconds(1_320),
            lastBeat: .seconds(1_200),
            stallTimeout: .seconds(120),
            deadline: .seconds(7_200)
        )

        #expect(verdict == .stalled)
    }

    @Test
    func verdictEnforcesTheOverallLimitEvenWhileBeatsContinue() {
        let beating = SyncWatchdog.verdict(
            now: .seconds(7_200),
            lastBeat: .seconds(7_199),
            stallTimeout: .seconds(120),
            deadline: .seconds(7_200)
        )
        let approaching = SyncWatchdog.verdict(
            now: .seconds(7_150),
            lastBeat: .seconds(7_149),
            stallTimeout: .seconds(120),
            deadline: .seconds(7_200)
        )

        #expect(beating == .exceededLimit)
        #expect(approaching == .wait(until: .seconds(7_200)))
    }

    @Test
    func theProductionClockDoesNotRunBackwardsAndSleepsUntilItsDeadline() async throws {
        let clock = SuspendingSyncClock()
        let start = clock.now()

        try await clock.sleep(until: start + .milliseconds(30))

        #expect(clock.now() >= start + .milliseconds(30))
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
        let clock = ManualSyncClock()
        let connector = SteppedConnector()
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            syncTimeout: .seconds(120),
            watchdogClock: clock,
            connectors: [connector]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        let sync = Task { try await coordinator.sync(id: record.id) }
        // The watchdog is asleep until 120 s. A beat at 100 s moves that to 220 s.
        await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(100))
        await connector.beat()
        clock.advance(by: .seconds(100))
        // Woken at 200 s, it found the beat and went back to sleep.
        await clock.waitForSleepCount(2)
        await connector.beat()
        clock.advance(by: .seconds(100))
        await clock.waitForSleepCount(3)
        // 300 s in, two and a half stall windows, and still running.
        await connector.finish()
        let synced = try await sync.value

        #expect(clock.now() == .seconds(300))
        #expect(synced.status == .ready)
        #expect(synced.documentCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSyncThatGoesQuietFailsAndIsCancelled() async throws {
        let fixture = try WatchdogFixture()
        let clock = ManualSyncClock()
        let connector = QuietAfterBeatsConnector(beatCount: 3)
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            syncTimeout: .seconds(120),
            watchdogClock: clock,
            connectors: [connector]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        let sync = Task { try await coordinator.sync(id: record.id) }
        await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(119))
        #expect(await fixture.repository.record(id: record.id)?.status == .syncing)
        clock.advance(by: .seconds(1))

        await #expect(throws: SyncWatchdog.stalledError(after: .seconds(120))) {
            try await sync.value
        }
        let saved = try #require(await fixture.repository.record(id: record.id))
        #expect(saved.status == .failed)
        #expect(saved.lastError == "The source sync stopped making progress for 2 minutes.")
        await connector.waitUntilCancelled()
        #expect(await fixture.repository.verifiedIndexHealth(for: record.id) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSyncThatBeatsForeverIsStoppedAtTheOverallLimit() async throws {
        let fixture = try WatchdogFixture()
        let clock = ManualSyncClock()
        let connector = BeatingConnector(beatInterval: .milliseconds(5), beatCount: .max)
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            syncTimeout: .seconds(120),
            maximumSyncDuration: .seconds(7_200),
            watchdogClock: clock,
            connectors: [connector]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        let sync = Task { try await coordinator.sync(id: record.id) }
        await clock.waitForSleepCount(1)
        // The connector never stops beating, so only the limit can end this.
        clock.advance(by: .seconds(7_200))

        await #expect(throws: SyncWatchdog.exceededLimitError(limit: .seconds(7_200))) {
            try await sync.value
        }
        #expect(await fixture.repository.record(id: record.id)?.status == .failed)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSourceIsNotScannedAgainWhileItsTimedOutScanIsStillStopping() async throws {
        let fixture = try WatchdogFixture()
        let clock = ManualSyncClock()
        // Ignores cancellation: it returns only when the test lets it.
        let connector = SteppedConnector()
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            syncTimeout: .seconds(120),
            watchdogClock: clock,
            connectors: [connector]
        )
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())

        let stalled = Task { try await coordinator.sync(id: record.id) }
        await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(120))
        await #expect(throws: SyncWatchdog.stalledError(after: .seconds(120))) {
            try await stalled.value
        }
        let afterStall = try #require(await fixture.repository.record(id: record.id))
        #expect(await coordinator.isStoppingPreviousSync(of: record.id))

        await #expect(throws: PreviousSyncStillStopping()) {
            try await coordinator.sync(id: record.id)
        }
        // The refused attempt is not a failure of the source: nothing about
        // the record moved, including its failure count and backoff.
        #expect(await fixture.repository.record(id: record.id) == afterStall)
        #expect(afterStall.consecutiveSyncFailures == 1)
        #expect(await connector.syncCount == 1)

        await connector.finish()
        while await coordinator.isStoppingPreviousSync(of: record.id) {
            await Task.yield()
        }
        let retry = Task { try await coordinator.sync(id: record.id) }
        await connector.finish()
        #expect(try await retry.value.status == .ready)
        #expect(await connector.syncCount == 2)
    }

    @MainActor
    @Test
    func theStoreShowsAStillStoppingSyncAsInProgressNotAsAProblem() async throws {
        let fixture = try WatchdogFixture()
        let record = ConnectorRecord(kind: .folder, displayName: "Large folder", configuration: .init(), status: .failed)
        try await fixture.repository.save(record)
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [])
        let store = SourceLibraryStore(repository: fixture.repository, coordinator: coordinator, database: fixture.database)
        await store.reload()

        await store.handleRefreshEvent(.started(record.id))
        await store.handleRefreshEvent(.stillStoppingPreviousSync(record.id))

        let latest = try #require(store.syncActivity.first)
        #expect(latest.state == .syncing)
        #expect(latest.detail == SourceLibraryStore.previousSyncStillStoppingDetail)
        #expect(!store.syncActivity.contains { $0.state == .needsAttention })
        #expect(store.alertMessage == nil)
        #expect(store.records.first { $0.id == record.id }?.status == .failed)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledRetryLeavesAFailedSourceFailedWithItsError() async throws {
        let fixture = try WatchdogFixture()
        let connector = HangingUntilCancelledConnector()
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        // A source with a verified, empty generation whose latest sync failed.
        var record = ConnectorRecord(
            kind: .calendar,
            displayName: "Calendar",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await fixture.repository.commitSourceGeneration(record: record, documents: [])
        record.status = .failed
        record.lastError = "No calendars are visible to NotchBrain."
        record.consecutiveSyncFailures = 2
        try await fixture.repository.save(record)
        let sourceID = record.id

        let sync = Task { try await coordinator.sync(id: sourceID) }
        await connector.waitUntilStarted()
        sync.cancel()
        await #expect(throws: CancellationError.self) {
            try await sync.value
        }

        let saved = try #require(await fixture.repository.record(id: record.id))
        #expect(saved.status == .failed)
        #expect(saved.lastError == "No calendars are visible to NotchBrain.")
        #expect(saved.consecutiveSyncFailures == 2)
        #expect(ConnectorPresentationState(
            record: saved,
            health: await fixture.repository.verifiedIndexHealth(for: record.id)
        ) == .failed(documentCount: 0, hasSearchableIndex: false))
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledRetryLeavesADeniedSourceNeedingAuthorization() async throws {
        let fixture = try WatchdogFixture()
        let connector = HangingUntilCancelledConnector()
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        let record = ConnectorRecord(
            kind: .calendar,
            displayName: "Calendar",
            configuration: .init(),
            status: .needsAuthorization,
            lastError: "Calendar permission denied."
        )
        try await fixture.repository.save(record)

        let sync = Task { try await coordinator.sync(id: record.id) }
        await connector.waitUntilStarted()
        sync.cancel()
        _ = try? await sync.value

        let saved = try #require(await fixture.repository.record(id: record.id))
        #expect(saved.status == .needsAuthorization)
        #expect(saved.lastError == "Calendar permission denied.")
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledFirstSyncStaysInterruptedAndACancelledRefreshStaysReady() async throws {
        let fixture = try WatchdogFixture()
        let connector = HangingUntilCancelledConnector()
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        let neverSynced = try await coordinator.create(kind: .calendar, displayName: "New", configuration: .init())
        let synced = ConnectorRecord(
            kind: .calendar,
            displayName: "Synced",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await fixture.repository.commitSourceGeneration(record: synced, documents: [])

        for id in [neverSynced.id, synced.id] {
            let sync = Task { try await coordinator.sync(id: id) }
            await connector.waitUntilStarted(count: id == neverSynced.id ? 1 : 2)
            sync.cancel()
            _ = try? await sync.value
            while await coordinator.isStoppingPreviousSync(of: id) { await Task.yield() }
        }

        // Recovery restarts the first; the second keeps its verified index.
        #expect(await fixture.repository.record(id: neverSynced.id)?.status == .syncing)
        #expect(await fixture.repository.record(id: synced.id)?.status == .ready)
        #expect(await fixture.repository.record(id: synced.id)?.lastError == nil)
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
    func backoffAppliesToEveryFailingSourceWhetherOrNotItEverSynced() {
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
        var recovered = syncedBefore
        recovered.status = .ready

        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: neverSynced) == failedAt.addingTimeInterval(1_200))
        #expect(!SyncRetryBackoff.allowsAutomaticRetry(of: neverSynced, at: failedAt.addingTimeInterval(1_199)))
        #expect(SyncRetryBackoff.allowsAutomaticRetry(of: neverSynced, at: failedAt.addingTimeInterval(1_200)))
        #expect(SyncRetryBackoff.allowsAutomaticRetry(of: neverSynced, at: failedAt.addingTimeInterval(-60)))
        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: syncedBefore) == failedAt.addingTimeInterval(1_200))
        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: legacyFailure) == nil)
        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: recovered) == nil)
    }

    @Test
    func schedulerBacksOffASourceThatSyncedOnceAndNowKeepsFailing() async throws {
        let failedAt = Date(timeIntervalSince1970: 1_780_000_000)
        let record = ConnectorRecord(
            kind: .browserProfile,
            displayName: "Browser",
            configuration: .init(initialSyncCompleted: true),
            status: .failed,
            lastSuccessfulSync: failedAt.addingTimeInterval(-86_400),
            consecutiveSyncFailures: 3,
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

        // Third failure: 20 minutes. Its last success is a day old, so without
        // the backoff it would be due at every tick.
        await scheduler.runDueRefresh(referenceDate: failedAt.addingTimeInterval(600))
        #expect(await refreshes.count == 0)
        await scheduler.runDueRefresh(referenceDate: failedAt.addingTimeInterval(1_200))
        #expect(await refreshes.count == 1)

        // A sync the user asks for is not held back.
        await scheduler.runRefresh([record])
        #expect(await refreshes.count == 2)
    }

    @Test
    func aSourceThatSyncedOnceKeepsItsIndexAndBacksOffWhileItFails() async throws {
        let fixture = try WatchdogFixture()
        let connector = SucceedingThenFailingConnector()
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])
        let record = try await coordinator.create(kind: .calendar, displayName: "Calendar", configuration: .init())
        _ = try await coordinator.sync(id: record.id)

        _ = try? await coordinator.sync(id: record.id)
        _ = try? await coordinator.sync(id: record.id)

        let failing = try #require(await fixture.repository.record(id: record.id))
        #expect(failing.status == .failed)
        #expect(failing.consecutiveSyncFailures == 2)
        #expect(failing.lastSuccessfulSync != nil)
        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: failing)
            == failing.lastSyncFailure?.addingTimeInterval(600))
        #expect(await fixture.repository.verifiedIndexHealth(for: record.id)?.documentCount == 1)
        #expect(try await fixture.database.searchChunks(matching: "KEPT-MARKER").count == 1)

        await connector.recover()
        let recovered = try await coordinator.sync(id: record.id)
        #expect(recovered.consecutiveSyncFailures == nil)
        #expect(SyncRetryBackoff.earliestAutomaticRetry(for: recovered) == nil)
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
    func recoveryTreatsTheCurrentAppleEventTimeoutMessageAsALegacyMailAutomationFailure() async throws {
        let fixture = try WatchdogFixture()
        let coordinator = LocalSourceCoordinator(
            repository: fixture.repository,
            connectors: [FailingThenSucceedingConnector(failures: 0, kind: .appleMail)]
        )
        let record = ConnectorRecord(
            kind: .appleMail,
            displayName: "Apple Mail",
            configuration: .init(),
            status: .failed,
            lastError: AppleScriptExecutor.applicationTimedOutMessage
        )
        try await fixture.repository.save(record)

        await coordinator.recoverInterruptedSyncs()

        #expect(await fixture.repository.record(id: record.id)?.status == .needsAuthorization)
    }

    @Test
    func fingerprintsForDocumentsTheIndexDoesNotHoldAreClearedSoTheNextScanRereads() async throws {
        let fixture = try WatchdogFixture()
        let fingerprints = [
            "/tmp/code/a.md": FileFingerprint(byteCount: 5, modifiedAt: nil, documentExternalIDs: ["/tmp/code/a.md"]),
            "/tmp/code/b.md": FileFingerprint(byteCount: 7, modifiedAt: nil, documentExternalIDs: ["/tmp/code/b.md"]),
        ]
        // What an earlier build left after a commit failed: fingerprints for
        // files whose documents never reached the index.
        let record = ConnectorRecord(
            kind: .folder,
            displayName: "Code",
            configuration: .init(localPath: "/tmp/code", fileFingerprints: fingerprints),
            status: .failed
        )
        try await fixture.repository.save(record)
        let connector = FingerprintTrustingScanConnector()
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])

        let first = try await coordinator.sync(id: record.id)
        #expect(first.documentCount == 0)
        #expect(first.configuration.fileFingerprints.isEmpty)
        #expect(await fixture.repository.record(id: record.id)?.configuration.fileFingerprints.isEmpty == true)
        #expect(try await fixture.database.connectorRecord(id: record.id)?.configuration.fileFingerprints.isEmpty == true)

        let second = try await coordinator.sync(id: record.id)
        #expect(second.documentCount == 2)
        #expect(second.configuration.fileFingerprints.count == 2)
        #expect(await connector.rereadCount == 1)
        #expect(try await fixture.database.searchChunks(matching: "RESTORED-MARKER").count == 2)
    }

    /// Mail and Messages list items a budgeted scan has not rebuilt yet, and
    /// keep one packed sync state as their fingerprints. A present item with
    /// no document is expected there, and must not cost them that state.
    @Test
    func aConnectorThatListsItemsWithoutDocumentsKeepsItsFingerprintsAcrossTheCommit() async throws {
        let fixture = try WatchdogFixture()
        let record = ConnectorRecord(kind: .appleMail, displayName: "Mail", configuration: .init())
        try await fixture.repository.save(record)
        let connector = BudgetedLibraryScanConnector()
        let coordinator = LocalSourceCoordinator(repository: fixture.repository, connectors: [connector])

        let first = try await coordinator.sync(id: record.id)
        #expect(first.documentCount == 1)
        #expect(first.configuration.fileFingerprints == BudgetedLibraryScanConnector.state)
        #expect(try await fixture.database.connectorRecord(id: record.id)?.configuration.fileFingerprints
            == BudgetedLibraryScanConnector.state)

        _ = try await coordinator.sync(id: record.id)
        #expect(await connector.statesSeen == [[:], BudgetedLibraryScanConnector.state])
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

/// A sync the test drives one step at a time. It ignores cancellation, the
/// way a blocked system call does: it returns only when told to finish.
private actor SteppedConnector: SourceConnector {
    private enum Step { case beat, finish }

    nonisolated let kind: SourceConnectorKind = .calendar
    private(set) var syncCount = 0
    private var pendingSteps: [Step] = []
    private var stepWaiter: CheckedContinuation<Step, Never>?
    private var acknowledgements: [CheckedContinuation<Void, Never>] = []

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        syncCount += 1
        while true {
            let step = await nextStep()
            if step == .beat { SyncHeartbeat.beat() }
            acknowledgements.removeFirst().resume()
            if step == .finish {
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
    }

    /// Returns after the running sync has beaten.
    func beat() async { await perform(.beat) }

    /// Returns after the running sync, or the next one, has been told to return.
    func finish() async { await perform(.finish) }

    private func perform(_ step: Step) async {
        await withCheckedContinuation { acknowledgement in
            acknowledgements.append(acknowledgement)
            if let stepWaiter {
                self.stepWaiter = nil
                stepWaiter.resume(returning: step)
            } else {
                pendingSteps.append(step)
            }
        }
    }

    private func nextStep() async -> Step {
        if !pendingSteps.isEmpty { return pendingSteps.removeFirst() }
        return await withCheckedContinuation { stepWaiter = $0 }
    }
}

private actor HangingUntilCancelledConnector: SourceConnector {
    nonisolated let kind: SourceConnectorKind = .calendar
    private var startCount = 0
    private var startWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        startCount += 1
        let satisfied = startWaiters.filter { $0.count <= startCount }
        startWaiters.removeAll { $0.count <= startCount }
        satisfied.forEach { $0.continuation.resume() }
        try await Task.sleep(for: .seconds(600))
        return []
    }

    func waitUntilStarted(count: Int = 1) async {
        if startCount >= count { return }
        await withCheckedContinuation { startWaiters.append((count, $0)) }
    }
}

private actor SucceedingThenFailingConnector: SourceConnector {
    nonisolated let kind: SourceConnectorKind = .calendar
    private var syncCount = 0
    private var hasRecovered = false

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        syncCount += 1
        guard syncCount == 1 || hasRecovered else {
            throw ConnectorError.sourceUnavailable("Controlled refresh failure")
        }
        return [
            ConnectorDocument(
                connectorID: record.id,
                externalID: "event",
                title: "Event",
                text: "KEPT-MARKER planning review",
                sourceLabel: "Calendar"
            )
        ]
    }

    func recover() { hasRecovered = true }
}

/// A budgeted library scan: one message rebuilt, one more listed as present
/// for a later scan, and the resume point kept as a single packed entry.
private actor BudgetedLibraryScanConnector: FileBackedSourceConnector {
    nonisolated let kind: SourceConnectorKind = .appleMail
    static let state = [
        "library-sync-state": FileFingerprint(byteCount: 1, modifiedAt: nil, documentExternalIDs: ["cursor:42"]),
    ]
    private(set) var statesSeen: [[String: FileFingerprint]] = []

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await scan(record: record).changedDocuments
    }

    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult {
        statesSeen.append(record.configuration.fileFingerprints)
        let rebuilt = statesSeen.count == 1
            ? [ConnectorDocument(
                connectorID: record.id,
                externalID: "message-new",
                title: "Newest",
                text: "BUDGET-MARKER newest message",
                sourceLabel: "Apple Mail"
            )]
            : []
        return FileBackedSyncResult(
            changedDocuments: rebuilt,
            presentExternalIDs: ["message-new", "message-pending"],
            fingerprints: Self.state
        )
    }
}

/// Reports every file it has a fingerprint for as present and unchanged, and
/// reads the two files only when it has none, as the folder connector does.
private actor FingerprintTrustingScanConnector: FileBackedSourceConnector {
    nonisolated let kind: SourceConnectorKind = .folder
    nonisolated var fingerprintsListEveryPresentDocument: Bool { true }
    private(set) var rereadCount = 0

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        try await scan(record: record).changedDocuments
    }

    func scan(record: ConnectorRecord) async throws -> FileBackedSyncResult {
        let known = record.configuration.fileFingerprints
        guard known.isEmpty else {
            return FileBackedSyncResult(
                changedDocuments: [],
                presentExternalIDs: known.values.flatMap(\.documentExternalIDs).sorted(),
                fingerprints: known
            )
        }
        rereadCount += 1
        let paths = ["/tmp/code/a.md", "/tmp/code/b.md"]
        return FileBackedSyncResult(
            changedDocuments: paths.map { path in
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: path,
                    title: path,
                    text: "RESTORED-MARKER \(path)",
                    sourceLabel: "Folder: Code"
                )
            },
            presentExternalIDs: paths,
            fingerprints: Dictionary(uniqueKeysWithValues: paths.map {
                ($0, FileFingerprint(byteCount: 1, modifiedAt: nil, documentExternalIDs: [$0]))
            })
        )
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
    nonisolated let kind: SourceConnectorKind
    private var remainingFailures: Int
    private(set) var syncCount = 0

    init(failures: Int, kind: SourceConnectorKind = .calendar) {
        remainingFailures = failures
        self.kind = kind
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
