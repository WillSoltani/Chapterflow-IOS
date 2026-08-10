import Foundation
import Networking

// WP-CONTRACT-03 — the durable hand-off of measured reading time.
//
// Teardown is the one moment where the model that owns the accrual is about to
// stop existing. `.onDisappear` fires because the reader is being popped, so
// the model can be deallocated in the same turn the hand-off is scheduled: a
// hand-off that first asks `guard let self` therefore drops intervals it had
// already CLAIMED out of the bank, and measured reading time silently
// disappears. That is precisely the loss this package exists to eliminate.
//
// So the hand-off is a value. It carries the claimed intervals, the ids, and
// the repository, and it answers for them on its own — the model's survival is
// not part of the path.

/// Everything needed to answer for reading time already claimed out of a
/// ``ReadingSessionAccrual``, held BY VALUE.
///
/// Every claimed interval has been removed from its accrual, so this value is
/// its single sender. It is answered for exactly once: accepted by the server,
/// durably owned by the SYNC-03 outbox, or handed back to the caller as
/// unrecorded. The deployed route performs an unconditional
/// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
/// and reads no `Idempotency-Key`, so "exactly once" is the client's job.
struct ReadingTimeHandOff: Sendable {

    /// The data boundary. A `Sendable` value: it does not reach back into the
    /// model, so the hand-off runs after the model is gone.
    let repository: any ReaderRepository
    let bookId: String
    let chapterId: String
    /// Client-minted session identity (the deployed route issues none), and
    /// never absent: it is what keeps two sittings' outbox rows apart, because
    /// the accrual token it is combined with restarts at 1 per reader model.
    let sessionId: String
    /// Intervals already removed from the accrual. Usually one; more only when
    /// a sitting banked past the deployed 1 h per-post ceiling.
    let claimed: [ReadingSessionAccrual.PendingPost]

    /// Whether there is anything to answer for.
    var isEmpty: Bool { claimed.isEmpty }

    /// Ends the reading session, offering the first claimed interval, and makes
    /// every interval the server did not take durable.
    ///
    /// The lifecycle call is made even with nothing to offer, so teardown stays
    /// observable — the deployed route has no lifecycle event and rejects a
    /// zero increment, so `nil` transmits nothing.
    ///
    /// - Returns: the intervals that are still unrecorded, in claim order.
    func endSessionAndPersist() async -> [ReadingSessionAccrual.PendingPost] {
        let accepted = await repository.endReadingSession(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: claimed.first
        )
        // Accepted means the server counted it; anything else is still owed.
        let owed = accepted ? Array(claimed.dropFirst()) : claimed
        return await persist(owed)
    }

    /// Makes every claimed interval durable without ending the session — the
    /// app is leaving the foreground, not the reader leaving the screen.
    ///
    /// - Returns: the intervals that are still unrecorded, in claim order.
    func persistClaimed() async -> [ReadingSessionAccrual.PendingPost] {
        await persist(claimed)
    }

    private func persist(
        _ posts: [ReadingSessionAccrual.PendingPost]
    ) async -> [ReadingSessionAccrual.PendingPost] {
        var unrecorded: [ReadingSessionAccrual.PendingPost] = []
        for post in posts {
            let durable = await repository.enqueueUnpostedReadingSession(
                bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
            )
            // Re-offering the same interval is a no-op — the outbox row is keyed
            // on a deterministic `mutationId` over a `@Attribute(.unique)`
            // column — but a refusal means it is NOT durable, so it stays owed.
            if !durable { unrecorded.append(post) }
        }
        return unrecorded
    }
}

/// Shorthand for the accrual's claimed-interval type, which appears in every
/// signature on the hand-off path.
typealias PendingReadingPost = ReadingSessionAccrual.PendingPost
