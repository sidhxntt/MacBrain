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
        var lastBeat: ContinuousClock.Instant
        var progress: SyncProgress?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let onBeat: (@Sendable (SyncProgress?) -> Void)?

    /// - Parameter onBeat: Called synchronously, on the reporting thread, for every beat.
    init(onBeat: (@Sendable (SyncProgress?) -> Void)? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(lastBeat: .now, progress: nil))
        self.onBeat = onBeat
    }

    static func beat(_ progress: SyncProgress? = nil) {
        current?.beat(progress)
    }

    func beat(_ progress: SyncProgress? = nil) {
        let now = ContinuousClock.now
        state.withLock { state in
            state.lastBeat = now
            if let progress {
                state.progress = progress
            }
        }
        onBeat?(progress)
    }

    var lastBeat: ContinuousClock.Instant {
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
        case wait(until: ContinuousClock.Instant)
        case stalled
        case exceededLimit
    }

    static func verdict(
        now: ContinuousClock.Instant,
        lastBeat: ContinuousClock.Instant,
        stallTimeout: Duration,
        deadline: ContinuousClock.Instant
    ) -> Verdict {
        if now >= deadline { return .exceededLimit }
        let stallDeadline = lastBeat.advanced(by: stallTimeout)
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
    /// passes without a beat or `deadline` is reached. The call does not wait
    /// for a cancelled operation to unwind: one that ignores cancellation must
    /// not be able to hold the sync open.
    static func run<T: Sendable>(
        stallTimeout: Duration,
        deadline: ContinuousClock.Instant,
        maximumDuration: Duration,
        heartbeat: SyncHeartbeat,
        priority: TaskPriority? = nil,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let result = SyncWatchdogRace<T>()
        // Starting counts as progress, so a heartbeat reused across batches
        // gives each batch a full stall window.
        heartbeat.beat()
        let work = Task(priority: priority) {
            do {
                let value = try await SyncHeartbeat.$current.withValue(heartbeat) {
                    try await operation()
                }
                await result.resolve(.success(value))
            } catch {
                await result.resolve(.failure(error))
            }
        }
        let watchdog = Task {
            let clock = ContinuousClock()
            while !Task.isCancelled {
                switch verdict(
                    now: clock.now,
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
        return try completed.get()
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

    func resolve(_ result: Result<Value, Error>) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(returning: result)
        continuation = nil
    }
}

/// Automatic retry spacing for a source whose every sync so far has failed.
///
/// Without it the refresh loop retried such a source at every tick forever.
/// A user-initiated refresh is never held back by this.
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
              record.lastSuccessfulSync == nil,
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
