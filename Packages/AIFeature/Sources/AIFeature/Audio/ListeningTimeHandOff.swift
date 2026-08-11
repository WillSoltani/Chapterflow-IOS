import Foundation
import Networking

// WP-AUDIO-02 — the durable hand-off of measured listening time.
//
// The moments listening time has to be answered for are exactly the moments the
// player is being torn down: a finalized account boundary, the scene leaving the
// foreground before the system kills the process. `AudioPlayerModel` may be
// released in the same turn the hand-off is scheduled, so a hand-off that begins
// with `guard let self` drops intervals it had already CLAIMED out of the bank —
// and those milliseconds exist nowhere else.
//
// So the hand-off is a value, exactly as `ReadingTimeHandOff` is on the reading
// side. It carries the claimed intervals, the ids, and the repository, and it
// answers for them on its own.

/// Everything needed to answer for listening time already claimed out of a
/// ``ReadingSessionAccrual``, held BY VALUE.
///
/// Every claimed interval has been removed from its accrual, so this value is
/// its single sender: the accrual will never offer it again. It is answered for
/// exactly once — durably owned by the SYNC-03 outbox, or handed back to the
/// caller as unrecorded. The deployed route performs an unconditional
/// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
/// and reads no `Idempotency-Key`, so "exactly once" is the client's job.
///
/// This hand-off deliberately does NOT transmit. It runs when the scope that
/// could legitimately post is ending, and posting there is how account A's
/// listening gets attributed to whoever is signed in next; the outbox row is
/// account-scoped, so recording it is account A writing its own measured time.
struct ListeningTimeHandOff: Sendable {

    /// The data boundary: a `Sendable` value that does not reach back into the
    /// model, so the hand-off completes after the model is gone.
    let repository: any AudioRepository
    let bookId: String
    /// The audio route's chapter key is a NUMBER, not the reader's chapter id.
    let chapterNumber: Int
    /// Client-minted identity, unique to one ``AudioPlayerModel``. Never a
    /// shared literal: the accrual token it is combined with restarts at 1 per
    /// accrual, so a constant would collide across sittings and the second row
    /// would be reported durable while its time was dropped.
    let sessionId: String
    /// Intervals already removed from the accrual. Usually one; more only when a
    /// sitting banked past the deployed 1 h per-post ceiling.
    let claimed: [ReadingSessionAccrual.PendingPost]

    /// Whether there is anything to answer for.
    var isEmpty: Bool { claimed.isEmpty }

    /// Makes every claimed interval durable.
    ///
    /// - Returns: the intervals that are still unrecorded, in claim order. The
    ///   caller owns them again and must keep them banked rather than report
    ///   them recorded.
    func persistClaimed() async -> [ReadingSessionAccrual.PendingPost] {
        var unrecorded: [ReadingSessionAccrual.PendingPost] = []
        for post in claimed {
            let durable = await repository.enqueueUnpostedListeningSession(
                bookId: bookId,
                chapterNumber: chapterNumber,
                sessionId: sessionId,
                post: post
            )
            // Re-offering the same interval is a no-op — the row is keyed on a
            // deterministic `mutationId` over a `@Attribute(.unique)` column —
            // but a refusal means it is NOT durable, so it stays owed.
            if !durable { unrecorded.append(post) }
        }
        return unrecorded
    }
}
