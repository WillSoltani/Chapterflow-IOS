import Foundation
import Testing
@testable import CoreKit

/// Deterministic gate: a one-shot signal awaited without polling.
///
/// Backed by an `AsyncStream` so `signal()` may be called from any isolation
/// and `wait()` suspends until the first signal arrives. No sleeps, no timing
/// assumptions — the wait ends the instant the signal fires.
private final class OneShotGate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream<Void>.makeStream()
    }

    func signal() {
        continuation.yield(())
        continuation.finish()
    }

    func wait() async {
        for await _ in stream { break }
    }
}

/// Main-actor mutable holder so operation closures can record observations
/// without capturing a mutable `var` across the closure boundary.
@MainActor
private final class Flag {
    var value = false
}

@MainActor
private final class Counter {
    var value = 0
    func increment() { value += 1 }
}

@Suite("TaskSlot")
struct TaskSlotTests {

    @Test("start runs the supplied operation")
    @MainActor
    func startRunsOperation() async {
        let slot = TaskSlot()
        let done = OneShotGate()
        let ran = Flag()
        slot.start {
            ran.value = true
            done.signal()
        }
        await done.wait()
        #expect(ran.value)
    }

    @Test("start cancels and replaces the prior task; the prior task observes cancellation")
    @MainActor
    func startCancelsPriorTask() async {
        let slot = TaskSlot()
        let priorStarted = OneShotGate()
        let priorFinished = OneShotGate()
        let priorSawCancellation = Flag()

        slot.start {
            priorStarted.signal()
            // Suspends until cancelled; cancellation interrupts the sleep
            // immediately, so this is deterministic, not a timing window.
            try? await Task.sleep(for: .seconds(60))
            priorSawCancellation.value = Task.isCancelled
            priorFinished.signal()
        }

        await priorStarted.wait()
        // Replacing the task must cancel the prior one.
        slot.start { }
        await priorFinished.wait()

        #expect(priorSawCancellation.value)
    }

    @Test("rapid re-trigger leaves exactly one live task")
    @MainActor
    func rapidRetriggerLeavesExactlyOneLiveTask() async {
        let slot = TaskSlot()
        let completions = Counter()

        for _ in 0..<10 {
            slot.start {
                try? await Task.sleep(for: .milliseconds(20))
                // Only a task that survives to completion (i.e. was never
                // cancelled by a replacement) counts.
                if !Task.isCancelled {
                    completions.increment()
                }
            }
        }

        await waitUntilTaskSlot(timeout: .seconds(5)) { completions.value == 1 }
        #expect(completions.value == 1)
        // The slot must outlive the wait: its deinit cancels the survivor.
        withExtendedLifetime(slot) {}
    }

    @Test("a main-actor stall longer than the timeout does not use up the wait")
    @MainActor
    func stallIsNotATimeout() async {
        let done = Flag()
        Task {
            usleep(300_000)
            try? await Task.sleep(for: .milliseconds(10))
            done.value = true
        }
        await waitUntilTaskSlot(timeout: .milliseconds(100)) { done.value }
        #expect(done.value)
    }

    @Test("the surviving replacement task is not spuriously cancelled")
    @MainActor
    func survivingTaskNotReportedCancelled() async {
        let slot = TaskSlot()
        let done = OneShotGate()
        let wasCancelled = Flag()

        slot.start { }
        slot.start {
            try? await Task.sleep(for: .milliseconds(5))
            wasCancelled.value = Task.isCancelled
            done.signal()
        }

        await done.wait()
        #expect(wasCancelled.value == false)
    }

    @Test("cancel stops the running task and clears isRunning")
    @MainActor
    func cancelStopsRunningTask() async {
        let slot = TaskSlot()
        let started = OneShotGate()
        let finished = OneShotGate()
        let sawCancellation = Flag()

        slot.start {
            started.signal()
            try? await Task.sleep(for: .seconds(60))
            sawCancellation.value = Task.isCancelled
            finished.signal()
        }

        await started.wait()
        #expect(slot.isRunning)
        slot.cancel()
        await finished.wait()

        #expect(sawCancellation.value)
        #expect(slot.isRunning == false)
    }

    @Test("releasing the slot cancels the running task via deinit")
    @MainActor
    func deinitCancelsRunningTask() async {
        let started = OneShotGate()
        let finished = OneShotGate()
        let sawCancellation = Flag()

        var slot: TaskSlot? = TaskSlot()
        slot?.start {
            started.signal()
            try? await Task.sleep(for: .seconds(60))
            sawCancellation.value = Task.isCancelled
            finished.signal()
        }

        await started.wait()
        // Drop the only strong reference; the isolated deinit must cancel.
        slot = nil
        await finished.wait()

        #expect(sawCancellation.value)
    }
}

/// Local deterministic condition wait (no fixed sleep window); mirrors the
/// anti-flake style of EngagementFeature's `waitUntil`.
///
/// The budget is counted in checks, not read from a clock. Package tests share one
/// main actor, and a synchronous sibling can hold it for seconds on a loaded CI
/// runner. A clock would charge that stall to work that never got a turn.
@MainActor
private func waitUntilTaskSlot(
    timeout: Duration = .seconds(5),
    _ condition: () -> Bool
) async {
    let interval = Duration.milliseconds(2)
    for _ in 0..<Int(timeout / interval) {
        if condition() { return }
        try? await Task.sleep(for: interval)
    }
}
