import Foundation

// MARK: - Re-trigger (CL-077, CL-073)
//
// A pass that leaves drainable rows starts the next pass by itself, after a wait
// on the injected clock: `retriggerFirstDelay`, doubling, capped at
// `retriggerDelayCap`. At most one wait is armed. It belongs to one lifecycle and
// one account, `stop()` and `start(userId:)` cancel and join it, and a pass
// started by anyone else replaces it.
//
// No wait follows an auth pause (only the user can repair the sign-in) or a pass
// that left nothing drainable, which also resets the schedule. None is armed with
// no network path either: each pass would spend attempts on rows that cannot
// leave the device, walking them to quarantine during an ordinary offline hour.
// The path's return starts the next pass instead (`networkPathChanged`).
//
// The schedule outlasts the server's stale-reservation window: a 409
// `idempotency_in_progress` left by a crashed request clears once the window
// passes (IDEMPOTENCY_STALE_RESERVATION_MS = 120 s, backend
// `app/app/api/book/_lib/idempotency-core.ts:38`), and a row answered 409 spends
// no attempt, so these waits keep going for as long as the answer stands. The
// cumulative wait reaches 120 s on the third pass.

extension SyncEngine {

    /// The wait after a first failed pass.
    static let retriggerFirstDelay: Duration = .seconds(30)
    /// The longest wait between passes.
    static let retriggerDelayCap: Duration = .seconds(15 * 60)

    /// The wait after `failedPasses` consecutive passes that left drainable rows.
    static func retriggerDelay(afterFailedPass failedPasses: Int) -> Duration {
        // 2^6 x 30 s is already above the cap, and the bound keeps the shift safe.
        let doublings = min(max(failedPasses, 1) - 1, 6)
        return min(retriggerFirstDelay * (1 << doublings), retriggerDelayCap)
    }

    /// Runs once a pass has ended and left the drain slot: a wait armed earlier
    /// could fire into a slot still marked busy, and be lost.
    func passEnded(_ end: DrainPassEnd, userId: String, lifecycleID: UUID) {
        guard acceptsDrainTriggers, self.lifecycleID == lifecycleID else { return }
        switch end {
        case .cancelled, .paused:
            return
        case .drained:
            failedPassStreak = 0
        case .owesRetry:
            failedPassStreak += 1
            guard hasNetworkPath else { return }
            armRetrigger(
                after: Self.retriggerDelay(afterFailedPass: failedPassStreak),
                userId: userId,
                lifecycleID: lifecycleID
            )
        }
    }

    private func armRetrigger(after delay: Duration, userId: String, lifecycleID: UUID) {
        cancelRetrigger()
        let clock = self.clock
        let taskID = UUID()
        retriggerTaskID = taskID
        retriggerTask = Task { [weak self] in
            do {
                try await sleep(on: clock, for: delay)
            } catch {
                return
            }
            await self?.fireRetrigger(id: taskID, userId: userId, lifecycleID: lifecycleID)
        }
    }

    private func fireRetrigger(id: UUID, userId: String, lifecycleID: UUID) {
        guard retriggerTaskID == id else { return }
        retriggerTask = nil
        retriggerTaskID = nil
        triggerDrain(userId: userId, lifecycleID: lifecycleID)
    }

    /// Cancels the armed wait. A pass already started is not affected.
    func cancelRetrigger() {
        retriggerTask?.cancel()
        retriggerTask = nil
        retriggerTaskID = nil
    }

    /// Cancels the armed wait and waits for its task to end, so a stopped or
    /// restarted account leaves nothing behind.
    func cancelAndJoinRetrigger() async {
        let task = retriggerTask
        cancelRetrigger()
        await task?.value
    }
}
