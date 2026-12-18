import Foundation
import Networking

// WP-CONTRACT-03 — truthful listening-time accounting.
//
// `POST /book/me/reading-sessions` performs an unconditional
// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
// onto the SAME daily total the product reports as minutes read, and reads no
// `Idempotency-Key` header. So every millisecond posted from here has to be a
// millisecond the listener actually spent, and it has to be posted at most once.
//
// The previous producer computed `currentGlobalTime - listeningStartTime`, i.e.
// MEDIA position. That inflated two ways:
//   • playback rate — 30 s of wall clock at 2.0x advanced media by 60 s and
//     posted 60000 ms;
//   • seeks — `listeningStartTime` was never re-anchored, so skipping forward
//     ten minutes credited ~600000 ms of listening that never happened.
// Both are gone: this file measures WALL CLOCK through the injected NET-02
// seam and re-anchors on every event that moves the playhead.

extension AudioPlayerModel {

    // MARK: - Measurement

    /// Starts measuring at the current instant, KEEPING whatever the previous
    /// sitting measured and the server has not accepted yet.
    ///
    /// `play()` runs on every chapter change, and it used to replace the
    /// accrual wholesale. That threw away real listening: a chapter finished
    /// offline (or with a failing post in flight) banked its minutes here, and
    /// picking the next chapter — the most ordinary thing a listener does —
    /// silently deleted them. The bank is not chapter-scoped; it is time the
    /// user actually spent, and the deployed route credits it to the DAY
    /// (`…/reading-sessions/route.ts:56-60`), not to a chapter.
    ///
    /// Re-anchoring instead of replacing also keeps an interval that is still
    /// on the wire owned by the sender that holds its token, so its
    /// `confirmPost`/`releasePost` still lands on the accrual that minted it.
    /// ``ReadingSessionAccrual/resume(at:)`` never credits the gap between the
    /// two sittings — only time measured from this instant forward.
    ///
    /// The one place that stops carrying is `stopForSessionBoundary()`, and it
    /// no longer discards: WP-AUDIO-02 claims the bank there and writes it to the
    /// LEAVING account's own outbox before clearing the accrual, so account A's
    /// minutes are neither posted with account B's credentials nor lost.
    ///
    /// What a carried interval is ATTRIBUTED to: whatever chapter — or book —
    /// is playing when the server finally accepts it. That is exact for the
    /// number the user sees, because the route credits the reading DAY at
    /// user scope (`ADD totalActiveMs :delta`, `book-metrics-repo.ts:111`) and
    /// reads the increment's own `occurredAt` for the day bucket. It is
    /// approximate for the opt-in usage analytics the route also writes, which
    /// tag `deltaMs` with the REQUEST's `bookId` (`route.ts:96-115`): carrying
    /// across a book change can tag one interval to the newer book. Losing the
    /// time outright was the worse answer, and the carry is bounded now: every
    /// backgrounding and every finalized boundary flushes the bank durably
    /// (``persistUnpostedListening()``), tagged with the book and chapter that
    /// were actually playing when it was measured.
    ///
    /// Carrying is only truthful because ``AudioPlayerModel/play(bookId:chapterNumber:offlineDirectory:startAt:)``
    /// calls ``parkListening()`` before it loads. The bank this resumes on top
    /// of therefore ends at the old chapter's last audible instant; the silent
    /// plan fetch and queue rebuild in between are outside every interval.
    func beginListening() {
        listeningAccrual.resume(at: listeningClock())
    }

    /// Banks the stretch since the previous observation and re-anchors.
    ///
    /// Called on seek, skip, and rate change: the elapsed wall clock up to that
    /// moment is real listening and is kept, while the playhead jump that
    /// follows contributes nothing because position is never consulted.
    /// A no-op while parked, so an idle player can never resume crediting here.
    func observeListening() {
        guard listeningAccrual.isMeasuring else { return }
        listeningAccrual.observeActivity(at: listeningClock())
    }

    /// Banks what was really listened to and STOPS the clock. Everything that
    /// happens after this — a pause, an interruption, an unplugged headphone, a
    /// session boundary, the silent load of the next chapter — contributes zero.
    func parkListening() {
        listeningAccrual.park(at: listeningClock())
    }

    /// Restarts measurement without crediting the parked gap.
    func resumeListening() {
        listeningAccrual.resume(at: listeningClock())
    }

    // MARK: - Heartbeat

    /// Starts the 30-second posting loop.
    ///
    /// The tick only decides *when* to offer time; the accrual decides how
    /// much, and a gap longer than
    /// ``ReadingSessionContract/maxCountedGapSeconds`` (a suspended app) folds
    /// to nothing rather than being credited.
    ///
    /// **A pause deliberately does not stop this loop, and cannot bill anything.**
    /// Only a session boundary and a terminal `.error` / `.chapterEnded` call
    /// ``stopHeartbeat()``, so a tick can and does land while the listener is
    /// paused. What such a tick can produce was read out of the accrual rather
    /// than assumed:
    ///
    ///  • ``parkListening()`` clears the accrual's anchor, and
    ///    ``ReadingSessionAccrual/beginPost(at:)`` folds elapsed time only
    ///    `if anchor != nil` — so a paused tick measures NOTHING. The wall clock
    ///    the listener is not spending cannot enter the bank at all.
    ///  • What it can still offer is an interval that was really listened to and
    ///    that nothing has accepted yet — the verbatim retry of a post the link
    ///    refused (same token, same `deltaMs`, same `occurredAt`). That is the
    ///    point of the loop, not a leak: the deployed route adds every delivery
    ///    it receives (`app/app/api/book/_lib/book-metrics-repo.ts:111`), and
    ///    single-flight plus `confirmPost`/`releasePost` is what keeps one
    ///    interval to one delivery.
    ///  • And it empties: the `pause` post banks and offers the tail, and a
    ///    failure of it is made durable by ``postAccruedListening(_:)``, which
    ///    claims the interval OUT of the accrual. Later ticks then find nothing
    ///    and return at `beginPost`'s `bankedMs >= minDeltaMs` guard.
    ///
    /// So stopping the loop on pause would buy no honesty and would delay the
    /// retry of time the listener genuinely spent. It is left running.
    func startHeartbeat() {
        stopHeartbeat()
        sessionHeartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, self.acceptsSessionWork else { break }
                self.postAccruedListening("heartbeat")
            }
        }
    }

    func stopHeartbeat() {
        sessionHeartbeatTask?.cancel()
        sessionHeartbeatTask = nil
    }

    /// Whether the reporting loop is live. Deterministic package-test evidence
    /// that a chapter boundary does not silently end reporting for the rest of
    /// the session.
    var hasListeningHeartbeatForTest: Bool { sessionHeartbeatTask != nil }

    // MARK: - Durability (WP-AUDIO-02)

    /// Takes every interval the accrual can still hand out into a value that
    /// answers for them on its own.
    ///
    /// Claiming is SYNCHRONOUS, before any suspension: the two callers run while
    /// the scope is ending, and an interval still sitting in the accrual when the
    /// model is released is measured time that exists nowhere else. The interval
    /// a post is still transmitting is deliberately not claimed — the deployed
    /// route adds every delivery it receives, so teardown must not re-send what
    /// is already on the wire; ``ReadingSessionAccrual/releasePost(_:)`` hands it
    /// to its sender instead, and ``postAccruedListening(_:)`` records it there.
    ///
    /// - Returns: `nil` when there is nothing to answer for, or when no chapter
    ///   is loaded — the audio row is keyed by book + chapter number, and a row
    ///   with invented ids is worse than a retained bank.
    private func claimListeningHandOff(firstOffer: ListeningFirstOffer? = nil) -> ListeningTimeHandOff? {
        guard let plan else { return nil }
        let claimed = listeningAccrual.claimAllForHandOff(at: listeningClock())
        guard !claimed.isEmpty else { return nil }
        return ListeningTimeHandOff(
            repository: player.listeningOutbox,
            bookId: plan.bookId,
            chapterNumber: plan.chapterNumber,
            sessionId: listeningIdentity,
            claimed: claimed,
            firstOffer: firstOffer
        )
    }

    /// Makes everything measured-and-unaccepted durable, without transmitting.
    ///
    /// Called wherever this process may not get another chance to answer for the
    /// time, and the set is deliberately wider than "the app backgrounded":
    ///
    ///  • the scene resigning active or entering the background (`AudioPlayerModel+Platform`);
    ///  • a finalized account boundary;
    ///  • **every live post that did not reach the server** — a foreground kill
    ///    (jetsam, a crash, a force-quit from the switcher) delivers no lifecycle
    ///    notification at all, so waiting for a transition is how an offline
    ///    commute still recorded zero minutes.
    ///
    /// Measurement itself is untouched — the accrual keeps its anchor, so
    /// background playback goes on being credited. Anything the outbox refuses
    /// comes back to the bank rather than being reported recorded.
    ///
    /// - Parameter firstOffer: the post that just failed, whose interval keeps the
    ///   identity it went out under even if the chapter has moved on since.
    func persistUnpostedListening(firstOffer: ListeningFirstOffer? = nil) async {
        guard let handOff = claimListeningHandOff(firstOffer: firstOffer) else { return }
        let unrecorded = await handOff.persistClaimed()
        for post in unrecorded { listeningAccrual.returnUnrecorded(post) }
    }

    /// Records an interval whose live post failed after the accrual had already
    /// been handed off — its bank is gone, so it must be made durable here.
    private func persistOrphanedListening(
        _ orphaned: ReadingSessionAccrual.PendingPost,
        bookId: String?,
        chapterNumber: Int?
    ) async {
        // No loaded chapter means no truthful row identity. Keep the time rather
        // than file it under an invented book.
        guard let bookId, !bookId.isEmpty, let chapterNumber else {
            return listeningAccrual.returnUnrecorded(orphaned)
        }
        let durable = await player.listeningOutbox.enqueueUnpostedListeningSession(
            bookId: bookId,
            chapterNumber: chapterNumber,
            sessionId: listeningIdentity,
            post: orphaned
        )
        if !durable { listeningAccrual.returnUnrecorded(orphaned) }
    }

    // MARK: - Transport

    /// Offers the measured increment to the server, once.
    ///
    /// ``ReadingSessionAccrual/beginPost(at:)`` is single-flight: while an
    /// interval is on the wire a second caller is answered `nil` rather than a
    /// second copy, because the route adds every delivery it receives. Time is
    /// released on acceptance — and on a cancellation that reached the wire,
    /// which is indistinguishable from acceptance on a route with no
    /// idempotency key; a genuine failure re-offers the SAME interval (same
    /// token, same `deltaMs`) on the next tick instead of losing it.
    func postAccruedListening(_ event: String) {
        guard acceptsSessionWork else { return }
        guard let post = listeningAccrual.beginPost(at: listeningClock()) else { return }
        let taskID = UUID()
        let bookId = plan?.bookId
        let chapterNumber = plan?.chapterNumber
        let identity = ListeningIntervalIdentity(
            bookId: bookId, chapterNumber: chapterNumber, sessionId: listeningIdentity, token: post.token
        )
        sessionEventTasks[taskID] = Task { @MainActor [weak self, player, sessionId] in
            let accepted = await player.postListeningSession(
                event: event,
                sessionId: sessionId,
                // The whole interval, not just its length. `post.increment`
                // carries the instant it ENDED, which is what picks the
                // server-side reading day (`…/reading-sessions/route.ts:56-60`).
                // Dropping it credited a retry to whatever day the retry landed
                // on, and a refused interval stays banked for up to 24 h
                // (``ReadingSessionContract/maxBankedMs``) — so the window in
                // which that is wrong is not small. The reading side passes
                // `post.increment` for exactly this reason.
                increment: post.increment,
                identity: identity
            )
            guard let self else { return }
            if accepted {
                self.listeningAccrual.confirmPost(post.token)
            } else if let orphaned = self.listeningAccrual.releasePost(post.token) {
                // A hand-off has already emptied the accrual, so re-banking this
                // interval would return real measured time to storage nothing
                // will read again. The accrual gave it UP to this sender, which
                // is now its single owner: record it durably, under the same
                // deterministic row id, so a later drain and a live post can
                // never both charge it.
                await self.persistOrphanedListening(
                    orphaned,
                    bookId: bookId,
                    chapterNumber: chapterNumber
                )
            } else {
                // Provably unrecorded and still owned here — nothing reached the
                // wire, or the server refused it. It is banked verbatim, and
                // that used to be the whole answer: the interval then lived in
                // memory until the app backgrounded. A kill in the FOREGROUND
                // emits no lifecycle notification, so an offline commute that
                // ended in a crash or a force-quit recorded zero minutes.
                //
                // Making it durable now costs nothing and cannot double-charge:
                // `claimAllForHandOff` REMOVES what it claims, so the live path
                // will not offer it again, and the outbox row is keyed on
                // `audio-session:<book>:<chapter>:<player>:<token>`. Retry moves
                // from the 30 s heartbeat to the SYNC-03 drain — the same
                // durable path reading time already uses — and the row carries
                // the instant the interval ENDED, so a drain the next morning
                // still credits the day it was listened to. The row carries the
                // key this post went out under, whatever is playing by now.
                let offered = bookId.flatMap { bookId in
                    chapterNumber.map {
                        ListeningFirstOffer(token: post.token, bookId: bookId, chapterNumber: $0)
                    }
                }
                await self.persistUnpostedListening(firstOffer: offered)
            }
            self.sessionEventTasks.removeValue(forKey: taskID)
        }
    }

    /// Awaits every session post currently in flight.
    ///
    /// Test seam. Production joins these tasks only at a lifecycle boundary
    /// (``AudioPlayerModel/pauseForSessionBoundary()`` /
    /// ``AudioPlayerModel/stopForSessionBoundary()``, which cancel them), but a
    /// test that asserts what reached the WIRE has to observe the hand-off
    /// itself: the accrual's own bookkeeping stays truthful even if the number
    /// is inflated on its way to `postListeningSession`.
    func awaitSessionPosts() async {
        while let (taskID, task) = sessionEventTasks.first {
            await task.value
            sessionEventTasks.removeValue(forKey: taskID)
        }
    }
}

// MARK: - One identity per interval (CL-072)

/// What names one interval on the wire, captured when the interval is offered.
///
/// `bookId`/`chapterNumber` are the model's plan at that moment. They are `nil`
/// only when the model has no plan yet, and then the player's own context names
/// the interval, as it does the post.
public struct ListeningIntervalIdentity: Sendable, Equatable {
    let bookId: String?
    let chapterNumber: Int?
    let sessionId: String
    let token: UInt64

    func key(playing context: (bookId: String, chapterNumber: Int)) -> String {
        ListeningSessionKey.mutationId(
            bookId: bookId ?? context.bookId,
            chapterNumber: chapterNumber ?? context.chapterNumber,
            sessionId: sessionId,
            token: token
        )
    }
}

/// The book and chapter an interval's failed post named, so the outbox row keeps
/// the post's key when the plan has moved on by the time the failure lands.
struct ListeningFirstOffer: Sendable, Equatable {
    let token: UInt64
    let bookId: String
    let chapterNumber: Int
}

// MARK: - ListeningTimeHandOff

/// Everything needed to answer for listening time already claimed out of a
/// ``ReadingSessionAccrual``, held BY VALUE.
///
/// The moments listening time has to be answered for are exactly the moments the
/// player is being torn down, and ``AudioPlayerModel`` may be released in the
/// same turn the hand-off is scheduled — so a hand-off that began with
/// `guard let self` would drop intervals it had already CLAIMED out of the bank,
/// and those milliseconds exist nowhere else. It is therefore a value, exactly
/// as `ReadingTimeHandOff` is on the reading side.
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
    /// The interval that already went out under a key naming another chapter.
    var firstOffer: ListeningFirstOffer?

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
            let offered = firstOffer?.token == post.token ? firstOffer : nil
            let durable = await repository.enqueueUnpostedListeningSession(
                bookId: offered?.bookId ?? bookId,
                chapterNumber: offered?.chapterNumber ?? chapterNumber,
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
