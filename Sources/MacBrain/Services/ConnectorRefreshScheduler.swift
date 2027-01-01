import Foundation

protocol ConnectorRefreshClock: Sendable {
    func sleep(for duration: Duration) async throws
    func now() async -> Date
}

struct ContinuousConnectorRefreshClock: ConnectorRefreshClock {
    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }

    func now() async -> Date { .now }
}

enum ConnectorRefreshEvent: Equatable, Sendable {
    case scheduled(Date)
    case started(UUID)
    case succeeded(UUID, Int)
    case failed(UUID, String)
    /// The source's previous sync was told to stop and has not returned yet,
    /// so this refresh did not start. Not a failure: the next tick retries.
    case stillStoppingPreviousSync(UUID)
    case stopped
}

actor ConnectorRefreshScheduler {
    typealias CandidateLoader = @Sendable () async -> [ConnectorRecord]
    typealias RefreshOperation = @Sendable (ConnectorRecord) async throws -> ConnectorRecord
    typealias EventSink = @Sendable (ConnectorRefreshEvent) async -> Void

    private let interval: Duration
    /// How old a source's last sync is when it is synced again. Longer than
    /// `interval`, the loop looks more often than it syncs, so a source is not
    /// left for another whole round because it was a few seconds short.
    private let dueAfter: Duration
    private let maximumConcurrentRefreshes: Int
    private let clock: any ConnectorRefreshClock
    private let loadCandidates: CandidateLoader
    private let refresh: RefreshOperation
    private let onEvent: EventSink
    private var loopTask: Task<Void, Never>?
    private var loopID: UUID?
    private var inFlightSourceIDs = Set<UUID>()
    /// Refreshes running now, across every tick. Ticks overlap, so the limit
    /// is kept here rather than per tick.
    private var activeRefreshCount = 0
    /// Refreshes started by the loop that have not finished. The loop does
    /// not wait for them: a first index of a large folder runs for many
    /// minutes, and every other source is still due at the next tick.
    private var tickRefreshTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var nextRunAt: Date?

    var isRunning: Bool { loopTask != nil }

    init(
        interval: Duration = .seconds(300),
        dueAfter: Duration? = nil,
        maximumConcurrentRefreshes: Int = 3,
        clock: any ConnectorRefreshClock = ContinuousConnectorRefreshClock(),
        loadCandidates: @escaping CandidateLoader,
        refresh: @escaping RefreshOperation,
        onEvent: @escaping EventSink = { _ in }
    ) {
        self.interval = interval
        self.dueAfter = dueAfter ?? interval
        self.maximumConcurrentRefreshes = max(1, maximumConcurrentRefreshes)
        self.clock = clock
        self.loadCandidates = loadCandidates
        self.refresh = refresh
        self.onEvent = onEvent
    }

    func start() {
        guard loopTask == nil else { return }
        let id = UUID()
        loopID = id
        loopTask = Task { [weak self] in
            await self?.runLoop(id: id)
        }
    }

    func stop() async {
        guard let task = loopTask else {
            nextRunAt = nil
            return
        }
        loopID = nil
        loopTask = nil
        nextRunAt = nil
        task.cancel()
        await task.value
        let refreshTasks = Array(tickRefreshTasks.values)
        tickRefreshTasks.removeAll()
        for refreshTask in refreshTasks { refreshTask.cancel() }
        for refreshTask in refreshTasks { await refreshTask.value }
        await onEvent(.stopped)
    }

    func runDueRefresh(referenceDate: Date? = nil) async {
        let now: Date
        if let referenceDate {
            now = referenceDate
        } else {
            now = await clock.now()
        }
        let loadedCandidates = await loadCandidates()
        var seenSourceIDs = Set<UUID>()
        let candidates = loadedCandidates.filter { record in
            guard seenSourceIDs.insert(record.id).inserted,
                  isRefreshEligible(record),
                  !inFlightSourceIDs.contains(record.id) else {
                return false
            }
            // A source that keeps failing waits out its backoff, whether or
            // not it ever synced.
            guard SyncRetryBackoff.allowsAutomaticRetry(of: record, at: now) else {
                return false
            }
            guard let lastSuccessfulSync = record.lastSuccessfulSync else {
                return true
            }
            return now.timeIntervalSince(lastSuccessfulSync) >= dueAfter.timeInterval
        }
        await runRefresh(candidates)
    }

    func runRefresh(_ candidates: [ConnectorRecord]) async {
        var seenSourceIDs = Set<UUID>()
        let candidates = candidates.filter { record in
            seenSourceIDs.insert(record.id).inserted
                && record.status != .paused
                && !inFlightSourceIDs.contains(record.id)
        }
        guard !candidates.isEmpty else { return }

        // A source leaves the in-flight set as soon as its own refresh ends,
        // not when the slowest refresh of this run does: the next tick runs
        // while a long refresh is still going, and must find the others free.
        var unfinishedSourceIDs = Set(candidates.map(\.id))
        inFlightSourceIDs.formUnion(unfinishedSourceIDs)
        defer { inFlightSourceIDs.subtract(unfinishedSourceIDs) }

        // At most `maximumConcurrentRefreshes` run at once across every tick.
        // A candidate that finds no free slot is not started; it is still due
        // at the next tick. A slot this run frees is filled from this run's
        // own remaining candidates.
        await withTaskGroup(of: RefreshOutcome.self) { group in
            var pending = candidates[...]
            while activeRefreshCount < maximumConcurrentRefreshes, let candidate = pending.popFirst() {
                activeRefreshCount += 1
                addRefresh(candidate, to: &group)
            }

            while let outcome = await group.next() {
                activeRefreshCount -= 1
                unfinishedSourceIDs.remove(outcome.sourceID)
                inFlightSourceIDs.remove(outcome.sourceID)
                switch outcome {
                case .succeeded(let sourceID, let documentCount):
                    await onEvent(.succeeded(sourceID, documentCount))
                case .failed(let sourceID, let message):
                    await onEvent(.failed(sourceID, message))
                case .stillStoppingPreviousSync(let sourceID):
                    await onEvent(.stillStoppingPreviousSync(sourceID))
                case .cancelled:
                    break
                }

                while !Task.isCancelled,
                      activeRefreshCount < maximumConcurrentRefreshes,
                      let candidate = pending.popFirst() {
                    activeRefreshCount += 1
                    addRefresh(candidate, to: &group)
                }
            }
        }
    }

    private func runLoop(id: UUID) async {
        while !Task.isCancelled, loopID == id {
            let scheduledAt = (await clock.now()).addingTimeInterval(interval.timeInterval)
            nextRunAt = scheduledAt
            await onEvent(.scheduled(scheduledAt))
            do {
                try await clock.sleep(for: interval)
            } catch {
                break
            }
            guard !Task.isCancelled, loopID == id else { break }
            // Sources still in flight from an earlier tick are skipped by
            // `runDueRefresh`, so a long sync is never started twice.
            let now = await clock.now()
            let refreshID = UUID()
            tickRefreshTasks[refreshID] = Task { [weak self] in
                await self?.runDueRefresh(referenceDate: now)
                await self?.tickRefreshFinished(refreshID)
            }
        }

        if loopID == id {
            loopID = nil
            loopTask = nil
            nextRunAt = nil
        }
    }

    private func tickRefreshFinished(_ refreshID: UUID) {
        tickRefreshTasks[refreshID] = nil
    }

    private func addRefresh(
        _ record: ConnectorRecord,
        to group: inout TaskGroup<RefreshOutcome>
    ) {
        let refresh = self.refresh
        let onEvent = self.onEvent
        group.addTask {
            guard !Task.isCancelled else { return .cancelled(record.id) }
            await onEvent(.started(record.id))
            do {
                try Task.checkCancellation()
                let refreshed = try await refresh(record)
                return .succeeded(record.id, refreshed.documentCount)
            } catch is CancellationError {
                return .cancelled(record.id)
            } catch is PreviousSyncStillStopping {
                return .stillStoppingPreviousSync(record.id)
            } catch {
                return .failed(record.id, error.localizedDescription)
            }
        }
    }

    private func isRefreshEligible(_ record: ConnectorRecord) -> Bool {
        switch record.status {
        case .ready, .syncing, .failed:
            true
        case .paused, .needsAuthorization:
            false
        }
    }
}

private enum RefreshOutcome: Sendable {
    case succeeded(UUID, Int)
    case failed(UUID, String)
    case stillStoppingPreviousSync(UUID)
    case cancelled(UUID)

    var sourceID: UUID {
        switch self {
        case .succeeded(let sourceID, _), .failed(let sourceID, _),
             .stillStoppingPreviousSync(let sourceID), .cancelled(let sourceID):
            sourceID
        }
    }
}

extension Duration {
    /// Shared by the refresh scheduler and the indexing jobs.
    var timeInterval: TimeInterval {
        let components = self.components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
