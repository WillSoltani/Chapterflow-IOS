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

    /// The background order (CL-018): every claimed interval is made durable
    /// FIRST, and only then does anything touch the network.
    ///
    /// The foreground close (``endSessionAndPersist()``) posts first and persists
    /// what the server refused, because the process is still alive to do the
    /// second half. A backgrounded process is not: iOS may suspend or kill it
    /// mid-POST, and before this a sitting whose POST never came back was lost
    /// with it. So here each interval's outbox row is written before any request
    /// for it starts, inside the background-task assertion the caller holds.
    ///
    /// Then the session's lifecycle end is made, offering ONE interval live — the
    /// first one whose row this repository can retire. Its live post carries the
    /// row's own `mutationId` as its `Idempotency-Key`
    /// (``ReadingSessionKey/mutationId(bookId:chapterId:sessionId:token:)``), the
    /// key the SYNC-03 drain sends for that row, and the row is retired when the
    /// server accepts it. Everything else stays with the outbox, its only poster.
    /// A repository that cannot stage (the protocol default) gets the outbox as
    /// the only poster for every interval, and the lifecycle end transmits
    /// nothing. An interval nothing could make durable is still offered live,
    /// because there is nothing else that could record it.
    ///
    /// **The window that remains until W8.** The deployed
    /// `POST /book/me/reading-sessions` reads no `Idempotency-Key` and adds every
    /// delivery. If the app dies after the server accepted the live post but
    /// before the row was retired, or a drain that fetched the row races the live
    /// post, the row is sent again under the same key and the deployed route
    /// counts it twice. Backend main (`22e021d84`) dedupes on that key
    /// (`runIdempotent`, `me/reading-sessions/route.ts:68-85`); the window closes
    /// when W8-BE-SHIP deploys it. Until then this trades a rare double count for
    /// never losing a sitting to a background kill.
    ///
    /// - Returns: the intervals that are still unrecorded, in claim order.
    func persistThenEndSession() async -> [ReadingSessionAccrual.PendingPost] {
        var staged: [ReadingSessionAccrual.PendingPost] = []
        var unrecorded: [ReadingSessionAccrual.PendingPost] = []
        for post in claimed {
            if await repository.stageReadingSession(
                bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
            ) {
                staged.append(post)
            } else if await repository.enqueueUnpostedReadingSession(
                bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
            ) == false {
                unrecorded.append(post)
            }
        }
        // Durable first; only now may anything go on the wire.
        let live = staged.first ?? unrecorded.first
        let accepted = await repository.endReadingSession(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: live
        )
        guard accepted, let live else { return unrecorded }
        if staged.first == live {
            await repository.retireStagedReadingSession(
                bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: live
            )
        }
        return unrecorded.filter { $0 != live }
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

/// The one identity of one measured interval, on every path that can send it.
///
/// It is the SYNC-03 outbox row's `mutationId`, which the drain sends as the
/// `Idempotency-Key` (`SyncDispatch` `send(endpoint, idempotencyKey:
/// snapshot.mutationId)`), and it is the key the live post sends too, so the
/// same interval is never posted under two keys (CL-018, invariant 29).
///
/// `sessionId` is what makes it an identity rather than a collision: the
/// accrual mints `token` from a counter that restarts at 1 per reader model, so
/// book + chapter + token alone repeats across sittings, and two sittings would
/// share one row — the second insert finding the first, its time reported
/// durable and silently dropped. The outbox path therefore never falls back to a
/// shared constant (`ReaderRepository.enqueueUnpostedReadingSession` takes a
/// non-optional identity, `ReaderModel.readingSessionIdentity`).
enum ReadingSessionKey {
    static func mutationId(bookId: String, chapterId: String, sessionId: String, token: UInt64) -> String {
        "reading-session:\(bookId):\(chapterId):\(sessionId):\(token)"
    }
}
