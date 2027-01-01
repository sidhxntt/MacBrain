import Foundation
import Testing
@testable import MacBrain

struct ConnectorRefreshSchedulerTests {
    @Test
    func refreshesOnlyDueSourcesWithBoundedConcurrencyAndFailureIsolation() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let dueRecords = (0..<4).map { index in
            ConnectorRecord(
                kind: .folder,
                displayName: "Due \(index)",
                configuration: .init(),
                status: .ready,
                lastSuccessfulSync: now.addingTimeInterval(index == 0 ? -300 : -600)
            )
        }
        let recent = ConnectorRecord(
            kind: .folder,
            displayName: "Recent",
            configuration: .init(),
            status: .ready,
            lastSuccessfulSync: now.addingTimeInterval(-299)
        )
        let paused = ConnectorRecord(
            kind: .folder,
            displayName: "Paused",
            configuration: .init(),
            status: .paused,
            lastSuccessfulSync: now.addingTimeInterval(-900)
        )
        let probe = SchedulerRefreshProbe(
            candidates: dueRecords + [dueRecords[0], recent, paused],
            failingSourceIDs: [dueRecords[1].id]
        )
        let events = SchedulerEventRecorder()
        let scheduler = ConnectorRefreshScheduler(
            interval: .seconds(300),
            maximumConcurrentRefreshes: 3,
            clock: ManualConnectorRefreshClock(now: now),
            loadCandidates: { await probe.loadCandidates() },
            refresh: { try await probe.refresh($0) },
            onEvent: { await events.record($0) }
        )

        let refreshTask = Task {
            await scheduler.runDueRefresh(referenceDate: now)
        }
        await probe.waitUntilStarted(count: 3)
        #expect(await probe.maximumConcurrency() == 3)
        await probe.releaseAll()
        await refreshTask.value

        #expect(await probe.startedSourceIDs() == Set(dueRecords.map(\.id)))
        #expect(await probe.refreshCount(for: dueRecords[0].id) == 1)
        #expect(await probe.refreshCount(for: recent.id) == 0)
        #expect(await probe.refreshCount(for: paused.id) == 0)
        #expect(await events.failedSourceIDs() == [dueRecords[1].id])
        #expect(await events.succeededSourceIDs().count == 3)
    }

    /// The loop looks every five minutes, whatever the chosen frequency.
    @Test
    func aLongerFrequencyLeavesARecentlySyncedSourceAlone() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let records = [-3_599.0, -3_600].map { age in
            ConnectorRecord(
                kind: .folder, displayName: "Folder", configuration: .init(), status: .ready,
                lastSuccessfulSync: now.addingTimeInterval(age)
            )
        }
        let probe = SchedulerRefreshProbe(candidates: records)
        let scheduler = ConnectorRefreshScheduler(
            interval: .seconds(300),
            dueAfter: .seconds(3_600),
            clock: ManualConnectorRefreshClock(now: now),
            loadCandidates: { await probe.loadCandidates() },
            refresh: { try await probe.refresh($0) }
        )

        let run = Task { await scheduler.runDueRefresh(referenceDate: now) }
        await probe.waitUntilStarted(count: 1)
        await probe.releaseAll()
        await run.value

        #expect(await probe.startedSourceIDs() == [records[1].id])
    }

    @Test
    func concurrentDueRunsCoalesceTheSameSource() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let record = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Apple Notes",
            configuration: .init(),
            status: .ready,
            lastSuccessfulSync: now.addingTimeInterval(-300)
        )
        let probe = SchedulerRefreshProbe(candidates: [record])
        let scheduler = ConnectorRefreshScheduler(
            clock: ManualConnectorRefreshClock(now: now),
            loadCandidates: { await probe.loadCandidates() },
            refresh: { try await probe.refresh($0) }
        )

        let first = Task { await scheduler.runDueRefresh(referenceDate: now) }
        await probe.waitUntilStarted(count: 1)
        let second = Task { await scheduler.runDueRefresh(referenceDate: now) }
        await second.value
        await probe.releaseAll()
        await first.value

        #expect(await probe.refreshCount(for: record.id) == 1)
    }

    @Test
    func loopWaitsExactlyFiveMinutesAndStopsCleanly() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let record = ConnectorRecord(
            kind: .calendar,
            displayName: "Apple Calendar",
            configuration: .init(),
            status: .ready
        )
        let clock = ManualConnectorRefreshClock(now: now)
        let probe = SchedulerRefreshProbe(candidates: [record], startsReleased: true)
        let scheduler = ConnectorRefreshScheduler(
            interval: .seconds(300),
            maximumConcurrentRefreshes: 2,
            clock: clock,
            loadCandidates: { await probe.loadCandidates() },
            refresh: { try await probe.refresh($0) }
        )

        await scheduler.start()
        await clock.waitForSleepRegistrations(1)
        await clock.advance(by: .seconds(299))
        #expect(await probe.refreshCount(for: record.id) == 0)

        await clock.advance(by: .seconds(1))
        await probe.waitUntilStarted(count: 1)
        await clock.waitForSleepRegistrations(2)
        await scheduler.stop()

        #expect(await probe.refreshCount(for: record.id) == 1)
        #expect(await clock.pendingSleepCount() == 0)
        #expect(await scheduler.isRunning == false)
    }

    /// Ticks overlap, so the limit holds across them: a run that finds every
    /// slot taken starts nothing, and its sources wait for a later run.
    @Test(.timeLimit(.minutes(1)))
    func theConcurrencyLimitHoldsAcrossOverlappingRuns() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let records = (0..<4).map {
            ConnectorRecord(kind: .folder, displayName: "Folder \($0)", configuration: .init(), status: .ready)
        }
        let probe = SchedulerRefreshProbe(candidates: records)
        let scheduler = ConnectorRefreshScheduler(
            maximumConcurrentRefreshes: 3,
            clock: ManualConnectorRefreshClock(now: now),
            loadCandidates: { await probe.loadCandidates() },
            refresh: { try await probe.refresh($0) }
        )

        let first = Task { await scheduler.runRefresh(Array(records[0..<3])) }
        await probe.waitUntilStarted(count: 3)
        await scheduler.runRefresh([records[3]])
        #expect(await probe.refreshCount(for: records[3].id) == 0)

        await probe.releaseAll()
        await first.value
        await scheduler.runRefresh([records[3]])
        #expect(await probe.refreshCount(for: records[3].id) == 1)
        #expect(await probe.maximumConcurrency() == 3)
    }

    @Test
    func aSourceStillStoppingItsPreviousSyncIsReportedAsSuchNotAsAFailure() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let record = ConnectorRecord(kind: .folder, displayName: "Large folder", configuration: .init(), status: .failed)
        let events = SchedulerEventRecorder()
        let scheduler = ConnectorRefreshScheduler(
            clock: ManualConnectorRefreshClock(now: now),
            loadCandidates: { [record] },
            refresh: { _ in throw PreviousSyncStillStopping() },
            onEvent: { await events.record($0) }
        )

        await scheduler.runRefresh([record])

        #expect(await events.all() == [.started(record.id), .stillStoppingPreviousSync(record.id)])
    }

    /// A first index of a large folder runs for many minutes. The loop must
    /// keep ticking meanwhile: every other source is still refreshed on time,
    /// and the long one is not started a second time.
    @Test(.timeLimit(.minutes(1)))
    func aLongRefreshDoesNotHoldBackTheNextTickForOtherSources() async throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let longSource = ConnectorRecord(kind: .folder, displayName: "Large folder", configuration: .init(), status: .syncing)
        let quickSource = ConnectorRecord(kind: .calendar, displayName: "Apple Calendar", configuration: .init(), status: .ready)
        let clock = ManualConnectorRefreshClock(now: now)
        let probe = LongRefreshProbe(candidates: [longSource, quickSource], blockingSourceID: longSource.id)
        let scheduler = ConnectorRefreshScheduler(
            interval: .seconds(300),
            clock: clock,
            loadCandidates: { await probe.loadCandidates() },
            refresh: { try await probe.refresh($0) }
        )

        await scheduler.start()
        await clock.waitForSleepRegistrations(1)
        await clock.advance(by: .seconds(300))
        await probe.waitUntilRefreshed(quickSource.id, count: 1)
        await probe.waitUntilRefreshed(longSource.id, count: 1)

        // The long refresh is still running, and the loop is asleep again.
        await clock.waitForSleepRegistrations(2)
        await clock.advance(by: .seconds(300))
        await probe.waitUntilRefreshed(quickSource.id, count: 2)
        #expect(await probe.refreshCount(for: longSource.id) == 1)

        await probe.releaseBlockedRefresh()
        await clock.waitForSleepRegistrations(3)
        await scheduler.stop()
        #expect(await probe.refreshCount(for: longSource.id) == 1)
        #expect(await scheduler.isRunning == false)
    }
}

/// Refreshes every source at once, except one that runs until released.
private actor LongRefreshProbe {
    private let candidates: [ConnectorRecord]
    private let blockingSourceID: UUID
    private var counts: [UUID: Int] = [:]
    private var blockedRefresh: CheckedContinuation<Void, Never>?
    private var isReleased = false
    private var waiters: [(UUID, Int, CheckedContinuation<Void, Never>)] = []

    init(candidates: [ConnectorRecord], blockingSourceID: UUID) {
        self.candidates = candidates
        self.blockingSourceID = blockingSourceID
    }

    func loadCandidates() -> [ConnectorRecord] { candidates }

    func refresh(_ record: ConnectorRecord) async throws -> ConnectorRecord {
        counts[record.id, default: 0] += 1
        let satisfied = waiters.filter { counts[$0.0, default: 0] >= $0.1 }
        waiters.removeAll { counts[$0.0, default: 0] >= $0.1 }
        for (_, _, waiter) in satisfied { waiter.resume() }
        if record.id == blockingSourceID, !isReleased {
            await withCheckedContinuation { blockedRefresh = $0 }
        }
        return record
    }

    func waitUntilRefreshed(_ sourceID: UUID, count: Int) async {
        if counts[sourceID, default: 0] >= count { return }
        await withCheckedContinuation { waiters.append((sourceID, count, $0)) }
    }

    func releaseBlockedRefresh() {
        isReleased = true
        blockedRefresh?.resume()
        blockedRefresh = nil
    }

    func refreshCount(for sourceID: UUID) -> Int { counts[sourceID, default: 0] }
}

private actor SchedulerRefreshProbe {
    private let candidates: [ConnectorRecord]
    private let failingSourceIDs: Set<UUID>
    private var released: Bool
    private var activeCount = 0
    private var maximumActiveCount = 0
    private var counts: [UUID: Int] = [:]
    private var startedIDs = Set<UUID>()
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(
        candidates: [ConnectorRecord],
        failingSourceIDs: Set<UUID> = [],
        startsReleased: Bool = false
    ) {
        self.candidates = candidates
        self.failingSourceIDs = failingSourceIDs
        released = startsReleased
    }

    func loadCandidates() -> [ConnectorRecord] { candidates }

    func refresh(_ record: ConnectorRecord) async throws -> ConnectorRecord {
        counts[record.id, default: 0] += 1
        startedIDs.insert(record.id)
        activeCount += 1
        maximumActiveCount = max(maximumActiveCount, activeCount)
        resumeSatisfiedStartWaiters()
        if !released {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        activeCount -= 1
        if failingSourceIDs.contains(record.id) {
            throw ConnectorError.failed("Controlled scheduler failure")
        }
        return record
    }

    func waitUntilStarted(count: Int) async {
        if counts.values.reduce(0, +) >= count { return }
        await withCheckedContinuation { continuation in
            startWaiters.append((count, continuation))
        }
    }

    func releaseAll() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func maximumConcurrency() -> Int { maximumActiveCount }
    func startedSourceIDs() -> Set<UUID> { startedIDs }
    func refreshCount(for sourceID: UUID) -> Int { counts[sourceID, default: 0] }

    private func resumeSatisfiedStartWaiters() {
        let total = counts.values.reduce(0, +)
        let satisfied = startWaiters.filter { $0.0 <= total }
        startWaiters.removeAll { $0.0 <= total }
        for (_, waiter) in satisfied { waiter.resume() }
    }
}

private actor SchedulerEventRecorder {
    private var events: [ConnectorRefreshEvent] = []

    func record(_ event: ConnectorRefreshEvent) { events.append(event) }
    func all() -> [ConnectorRefreshEvent] { events }

    func failedSourceIDs() -> [UUID] {
        events.compactMap { event in
            guard case .failed(let sourceID, _) = event else { return nil }
            return sourceID
        }
    }

    func succeededSourceIDs() -> [UUID] {
        events.compactMap { event in
            guard case .succeeded(let sourceID, _) = event else { return nil }
            return sourceID
        }
    }
}

private actor ManualConnectorRefreshClock: ConnectorRefreshClock {
    private struct Sleeper {
        let deadline: Date
        let continuation: CheckedContinuation<Void, Error>
    }

    private var currentDate: Date
    private var sleepers: [UUID: Sleeper] = [:]
    private var cancelledBeforeRegistration = Set<UUID>()
    private var sleepRegistrations = 0
    private var registrationWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(now: Date) {
        currentDate = now
    }

    func now() -> Date { currentDate }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || cancelledBeforeRegistration.remove(id) != nil {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                sleepers[id] = Sleeper(
                    deadline: currentDate.addingTimeInterval(duration.timeInterval),
                    continuation: continuation
                )
                sleepRegistrations += 1
                resumeSatisfiedRegistrationWaiters()
            }
        } onCancel: {
            Task { await self.cancelSleep(id: id) }
        }
    }

    func advance(by duration: Duration) {
        currentDate = currentDate.addingTimeInterval(duration.timeInterval)
        let due = sleepers.filter { $0.value.deadline <= currentDate }
        for (id, sleeper) in due {
            sleepers[id] = nil
            sleeper.continuation.resume()
        }
    }

    func waitForSleepRegistrations(_ count: Int) async {
        if sleepRegistrations >= count { return }
        await withCheckedContinuation { continuation in
            registrationWaiters.append((count, continuation))
        }
    }

    func pendingSleepCount() -> Int { sleepers.count }

    private func cancelSleep(id: UUID) {
        guard let sleeper = sleepers.removeValue(forKey: id) else {
            cancelledBeforeRegistration.insert(id)
            return
        }
        sleeper.continuation.resume(throwing: CancellationError())
    }

    private func resumeSatisfiedRegistrationWaiters() {
        let satisfied = registrationWaiters.filter { $0.0 <= sleepRegistrations }
        registrationWaiters.removeAll { $0.0 <= sleepRegistrations }
        for (_, waiter) in satisfied { waiter.resume() }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let components = self.components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
