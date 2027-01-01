import Foundation

/// A `SyncClock` that keeps running while the Mac sleeps, like
/// `Task.sleep(for:)`: for waits that belong to a question the user asked
/// (a response timeout, a retrieval budget), not to background work.
///
/// Code that gives up after a while takes its clock as a parameter, so a test
/// can move time by hand instead of racing the machine it runs on.
struct ContinuousSyncClock: SyncClock {
    private static let origin = ContinuousClock.now

    func now() -> Duration {
        Self.origin.duration(to: .now)
    }

    func sleep(until deadline: Duration) async throws {
        try await ContinuousClock().sleep(until: Self.origin.advanced(by: deadline))
    }
}
