import Testing
import Foundation
import os

/// A controllable wall clock for reading-time accounting tests.
///
/// Reading time is measured against a clock, so asserting "exactly 3 seconds were
/// reported" against the real one would be asserting how fast the machine ran.
/// Tests drive this instead and get exact millisecond expectations.
final class TestClock: Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(start: Date = Date(timeIntervalSince1970: 1_000_000)) {
        state = OSAllocatedUnfairLock(initialState: start)
    }

    /// The clock closure to hand to the code under test.
    var read: @Sendable () -> Date {
        { self.state.withLock { $0 } }
    }

    /// Moves the clock forward by `seconds`.
    func advance(_ seconds: TimeInterval) {
        state.withLock { $0.addTimeInterval(seconds) }
    }
}

/// Polls `condition` every 5 ms on the main actor until it returns `true`.
/// Records a test failure if `timeout` elapses before the condition is satisfied.
@MainActor
func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: () async -> Bool
) async {
    let deadline = ContinuousClock().now + timeout
    while !(await condition()) {
        if ContinuousClock().now >= deadline {
            Issue.record("waitUntil timed out after \(timeout)")
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}
