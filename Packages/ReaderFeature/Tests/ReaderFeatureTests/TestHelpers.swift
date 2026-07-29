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

/// A one-shot gate a test can hold an async call open on.
///
/// Some guarantees are only observable *while* a write is in flight — "teardown
/// does not cancel a report that is already flying" is one. Sleeping and hoping
/// to land inside the window makes that test a coin flip; this makes it exact.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Whether anything is currently parked on the gate. Lets a test act at a
    /// precise moment instead of sleeping and hoping.
    var hasWaiter: Bool { lock.withLock { !waiters.isEmpty } }

    /// Suspends until ``open()`` is called. Returns immediately once open.
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    /// Releases every waiter, now and in future. Idempotent.
    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for continuation in pending { continuation.resume() }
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
