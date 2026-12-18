import Foundation

// MARK: - Held writes (CL-078)

extension SyncEngine {

    /// Settings' Try Again: returns the rows held at the retry ceiling to the
    /// outbox with a fresh attempt budget, then waits for the pass that carries
    /// them. Their `mutationId` (the `Idempotency-Key`) is unchanged.
    ///
    /// Rows held for a structural reason stay held: re-sending them cannot
    /// succeed. ``SyncStatus/retryableQuarantinedCount`` is the count this can
    /// act on, so a surface never offers a retry it cannot deliver.
    ///
    /// - Returns: how many rows went back. `0` after ``stop()`` or when the
    ///   journal could not be written.
    @discardableResult
    public func retryHeldWrites(userId: String) async -> Int {
        guard acceptsDrainTriggers else { return 0 }
        var requeued = 0
        do {
            requeued = try await store.requeueRetryExhaustedMutations(userId: userId)
            logger.info("SyncEngine: user retry re-queued \(requeued, privacy: .public) held write(s)")
        } catch {
            logger.error("SyncEngine: could not re-queue held writes")
        }
        await drainPendingWork(userId: userId)
        return requeued
    }
}
