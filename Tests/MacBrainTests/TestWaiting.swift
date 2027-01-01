import Foundation
import Testing

/// Waiting for events instead of for time.
///
/// A test that sleeps "long enough" fails when the Mac is busy, and one that
/// asserts "this took under 250 ms" measures the load, not the code. The
/// tests here hold a request open, move a `ManualSyncClock`, and wait for
/// the state the code under test must reach.

struct WaitExpired: Error, CustomStringConvertible {
    let what: String
    var description: String { "Gave up waiting for: \(what)" }
}

/// Returns once `condition` holds. `limit` is no part of what a test proves:
/// it only turns a hang into a failure that says what never happened.
func eventually(
    _ what: String,
    limit: Duration = .seconds(300),
    isolation: isolated (any Actor)? = #isolation,
    _ condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + limit
    while try await !condition() {
        guard ContinuousClock.now < deadline else { throw WaitExpired(what: what) }
        try await Task.sleep(for: .milliseconds(2))
    }
}

extension Trait where Self == TimeLimitTrait {
    /// Ends a test that hangs. It is not a performance bound: Swift Testing
    /// starts the clock when the test starts, and in a full run beside a
    /// build a test of a few milliseconds can wait over a minute for a
    /// thread, which a one-minute limit reported as a failure.
    static var hangGuard: Self { .timeLimit(.minutes(15)) }
}

/// A request a fake provider keeps open until the test releases it, for
/// "the app does not wait for this": whatever the test observes while
/// `isHeld` is true happened without the request's result.
final class HeldRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var arrivals = 0
    private var isReleased = false
    private var held: [CheckedContinuation<Void, Never>] = []

    /// Called by the fake. Ignores cancellation, like a server that does.
    func hold() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumesNow = lock.withLock {
                arrivals += 1
                if !isReleased { held.append(continuation) }
                return isReleased
            }
            if resumesNow { continuation.resume() }
        }
    }

    var isHeld: Bool { lock.withLock { !held.isEmpty } }

    func waitUntilHeld() async throws {
        try await eventually("a request to be held") { isHeld }
    }

    func release() {
        let waiting = lock.withLock {
            isReleased = true
            defer { held.removeAll() }
            return held
        }
        waiting.forEach { $0.resume() }
    }
}
