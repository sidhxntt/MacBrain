import Foundation
import os

/// What a running sync is doing, in a form the source list can show.
struct SyncProgress: Equatable, Sendable {
    let activity: String
    let completed: Int
    let total: Int?

    init(activity: String, completed: Int, total: Int? = nil) {
        self.activity = activity
        self.completed = completed
        self.total = total
    }

    var description: String {
        if let total {
            return "\(activity) · \(completed) of \(total)"
        }
        return "\(activity) · \(completed)"
    }
}

/// Time as the sync watchdog measures it: monotonic, and standing still
/// while the Mac sleeps. A sync that was merely suspended with the machine has
/// not stalled, and must not come back to an expired deadline.
protocol SyncClock: Sendable {
    /// Time elapsed on this clock since a fixed, arbitrary origin.
    func now() -> Duration
    func sleep(until deadline: Duration) async throws
}

struct SuspendingSyncClock: SyncClock {
    private static let origin = SuspendingClock.now

    func now() -> Duration {
        Self.origin.duration(to: .now)
    }

    func sleep(until deadline: Duration) async throws {
        try await SuspendingClock().sleep(until: Self.origin.advanced(by: deadline), tolerance: nil)
    }
}

/// Liveness signal for one running connector sync.
///
/// The coordinator binds an instance to the sync's task, so a connector reports
/// progress with `SyncHeartbeat.beat()` from anywhere in its call tree without
/// the instance being threaded through every connector signature. A connector
/// that never beats keeps the old behaviour: it has one stall window to finish.
///
/// Task-local values do not follow work onto a GCD queue or a detached task.
/// Capture `SyncHeartbeat.current` before leaving structured concurrency and
/// call the instance directly.
final class SyncHeartbeat: Sendable {
    @TaskLocal static var current: SyncHeartbeat?

    private struct State {
        var lastBeat: Duration
        var progress: SyncProgress?
    }

    let clock: any SyncClock
    private let state: OSAllocatedUnfairLock<State>
    private let onBeat: (@Sendable (SyncProgress?) -> Void)?

    /// - Parameter onBeat: Called synchronously, on the reporting thread, for every beat.
    init(
        clock: any SyncClock = SuspendingSyncClock(),
        onBeat: (@Sendable (SyncProgress?) -> Void)? = nil
    ) {
        self.clock = clock
        state = OSAllocatedUnfairLock(initialState: State(lastBeat: clock.now(), progress: nil))
        self.onBeat = onBeat
    }

    static func beat(_ progress: SyncProgress? = nil) {
        current?.beat(progress)
    }

    func beat(_ progress: SyncProgress? = nil) {
        let now = clock.now()
        state.withLock { state in
            state.lastBeat = now
            if let progress {
                state.progress = progress
            }
        }
        onBeat?(progress)
    }

    /// When the latest beat happened, on `clock`.
    var lastBeat: Duration {
        state.withLock { $0.lastBeat }
    }

    var progress: SyncProgress? {
        state.withLock { $0.progress }
    }
}

/// Fails a sync that stops reporting progress, instead of one that merely takes
/// long. A large folder may legitimately scan for many minutes; a hung one goes
/// quiet.
enum SyncWatchdog {
    enum Verdict: Equatable {
        case wait(until: Duration)
        case stalled
        case exceededLimit
    }

    /// The operation was told to stop but has not returned yet. `reason` is
    /// why the sync ended; `worker` finishes when the operation has unwound.
    struct AbandonedWorker: Error {
        let reason: Error
        let worker: Task<Void, Never>
    }

    /// All three times are readings of the same `SyncClock`.
    static func verdict(
        now: Duration,
        lastBeat: Duration,
        stallTimeout: Duration,
        deadline: Duration
    ) -> Verdict {
        if now >= deadline { return .exceededLimit }
        let stallDeadline = lastBeat + stallTimeout
        if now >= stallDeadline { return .stalled }
        return .wait(until: min(stallDeadline, deadline))
    }

    static func stalledError(after stallTimeout: Duration) -> ConnectorError {
        .failed("The source sync stopped making progress for \(describe(stallTimeout)).")
    }

    static func exceededLimitError(limit: Duration) -> ConnectorError {
        .failed("The source sync was stopped after running for \(describe(limit)).")
    }

    /// Runs `operation` with `heartbeat` bound as `SyncHeartbeat.current`.
    ///
    /// The operation is cancelled, and this call throws, once `stallTimeout`
    /// passes without a beat or `deadline` (a reading of the heartbeat's
    /// clock) is reached. The call does not wait for a cancelled operation to
    /// unwind, because one that ignores cancellation must not be able to hold
    /// the sync open. If the operation is still running when this call ends,
    /// the error is an `AbandonedWorker` carrying the task to wait on.
    static func run<T: Sendable>(
        stallTimeout: Duration,
        deadline: Duration,
        maximumDuration: Duration,
        heartbeat: SyncHeartbeat,
        priority: TaskPriority? = nil,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let clock = heartbeat.clock
        let result = SyncWatchdogRace<T>()
        // Starting counts as progress, so a heartbeat reused across batches
        // gives each batch a full stall window.
        heartbeat.beat()
        let work = Task(priority: priority) {
            do {
                let value = try await SyncHeartbeat.$current.withValue(heartbeat) {
                    try await operation()
                }
                await result.workerFinished(.success(value))
            } catch {
                await result.workerFinished(.failure(error))
            }
        }
        let watchdog = Task {
            while !Task.isCancelled {
                switch verdict(
                    now: clock.now(),
                    lastBeat: heartbeat.lastBeat,
                    stallTimeout: stallTimeout,
                    deadline: deadline
                ) {
                case .wait(let instant):
                    do {
                        try await clock.sleep(until: instant)
                    } catch {
                        return
                    }
                case .stalled:
                    work.cancel()
                    await result.resolve(.failure(stalledError(after: stallTimeout)))
                    return
                case .exceededLimit:
                    work.cancel()
                    await result.resolve(.failure(exceededLimitError(limit: maximumDuration)))
                    return
                }
            }
        }
        let completed = await withTaskCancellationHandler {
            await result.wait()
        } onCancel: {
            work.cancel()
            watchdog.cancel()
            Task {
                await result.resolve(.failure(CancellationError()))
            }
        }
        work.cancel()
        watchdog.cancel()
        switch completed {
        case .success(let value):
            return value
        case .failure(let error):
            if await result.isWorkerFinished {
                throw error
            }
            throw AbandonedWorker(reason: error, worker: work)
        }
    }

    private static func describe(_ duration: Duration) -> String {
        let seconds = max(1, Int(duration.components.seconds))
        if seconds >= 3_600, seconds.isMultiple(of: 3_600) {
            return seconds == 3_600 ? "1 hour" : "\(seconds / 3_600) hours"
        }
        if seconds >= 60, seconds.isMultiple(of: 60) {
            return seconds == 60 ? "1 minute" : "\(seconds / 60) minutes"
        }
        return seconds == 1 ? "1 second" : "\(seconds) seconds"
    }
}

private actor SyncWatchdogRace<Value: Sendable> {
    private var result: Result<Value, Error>?
    private var continuation: CheckedContinuation<Result<Value, Error>, Never>?
    private(set) var isWorkerFinished = false

    func wait() async -> Result<Value, Error> {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
            }
        }
    }

    func workerFinished(_ result: Result<Value, Error>) {
        isWorkerFinished = true
        resolve(result)
    }

    func resolve(_ result: Result<Value, Error>) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(returning: result)
        continuation = nil
    }
}

/// Automatic retry spacing for a source that keeps failing, whether or not it
/// ever synced.
///
/// Without it the refresh loop retried such a source at every tick forever.
/// A source that synced before keeps answering from its verified index while
/// it backs off. A user-initiated sync is never held back by this.
enum SyncRetryBackoff {
    static let initialDelay: TimeInterval = 300
    static let maximumDelay: TimeInterval = 7_200

    /// 5 minutes after the first failure, doubling per further failure, capped at 2 hours.
    static func delay(afterConsecutiveFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        // The cap is reached after six failures; bounding the exponent keeps
        // an absurd persisted count from overflowing.
        let doublings = min(failures - 1, 16)
        return min(initialDelay * Double(1 << doublings), maximumDelay)
    }

    /// The earliest moment an automatic retry may run, or nil when the record is not backing off.
    static func earliestAutomaticRetry(for record: ConnectorRecord) -> Date? {
        guard record.status == .failed,
              let failures = record.consecutiveSyncFailures, failures > 0,
              let lastFailure = record.lastSyncFailure else {
            return nil
        }
        return lastFailure.addingTimeInterval(delay(afterConsecutiveFailures: failures))
    }

    static func allowsAutomaticRetry(of record: ConnectorRecord, at now: Date) -> Bool {
        guard let earliest = earliestAutomaticRetry(for: record) else { return true }
        // A failure stamped in the future means the system clock moved back.
        // Retry rather than wait out a delay of unknown length.
        if let lastFailure = record.lastSyncFailure, lastFailure > now { return true }
        return now >= earliest
    }
}
