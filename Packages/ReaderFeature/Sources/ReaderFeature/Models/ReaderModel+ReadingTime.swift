import Foundation
import Networking

// WP-CONTRACT-03 — the reader's reading-time accounting.
//
// Extracted from `ReaderModel.swift` to keep that file inside the 600-line
// budget. This is the number the product reports back as "minutes read", so
// every rule here is about only ever counting time that was actually observed,
// and counting it exactly once: the deployed route performs an unconditional
// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
// and reads no `Idempotency-Key`.

extension ReaderModel {

    /// The instant up to which reading may be credited: `now` while the reader
    /// is active, otherwise the last observed activity — an idle tail is not
    /// reading, and the same rule governs heartbeats and teardown.
    func creditableInstant(_ now: Date) -> Date {
        now.timeIntervalSince(lastActivityDate) < Self.inactivityThreshold ? now : lastActivityDate
    }

    // MARK: - Heartbeats

    /// Starts the 30-second heartbeat loop.
    public func startHeartbeats() {
        stopHeartbeats()
        guard case .loaded(let controlsModel) = phase else { return }
        let chapterId = controlsModel.resolvedChapter.chapterId
        let bId = bookId
        let repo = repository
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                await self.sendReadingIncrement(bookId: bId, chapterId: chapterId, repo: repo)
            }
        }
    }

    /// One heartbeat pass: measure, post, and only then release the time.
    ///
    /// Sleeping across a background gap makes the tick arrive late, so the
    /// accrual — not the tick count — decides how much time is real, and a gap
    /// longer than ``ReadingSessionContract/maxCountedGapSeconds`` contributes
    /// nothing. Time that the server does not accept stays banked for the next
    /// pass under the same post identity, so it is neither lost nor counted
    /// twice — and while this pass is in flight the accrual hands that interval
    /// to no one else, because the deployed route is an unconditional ADD.
    func sendReadingIncrement(
        bookId: String,
        chapterId: String,
        repo: any ReaderRepository
    ) async {
        let now = readingClock()
        let isActive = now.timeIntervalSince(lastActivityDate) < Self.inactivityThreshold
        let credited = creditableInstant(now)
        // An idle reader stops the clock at their last observed activity, so the
        // idle tail is never counted — but whatever was genuinely read before it
        // is still flushed rather than held until teardown.
        if !isActive { accrual.park(at: credited) }
        guard let post = accrual.beginPost(at: credited) else { return }
        let identity = readingSessionIdentity
        let accepted = await repo.postReadingHeartbeat(
            bookId: bookId, chapterId: chapterId, sessionId: identity, post: post
        )
        if accepted {
            accrual.confirmPost(post.token)
        } else if let orphaned = accrual.releasePost(post.token) {
            await recordOrphanedIncrement(
                orphaned,
                bookId: bookId,
                chapterId: chapterId,
                sessionId: identity,
                repo: repo
            )
        }
    }

    /// Makes durable an interval that came back off the wire AFTER a hand-off
    /// had already emptied the accrual.
    ///
    /// A hand-off deliberately leaves the transmitting interval alone: the
    /// deployed route is an unconditional ADD (`book-metrics-repo.ts:111`), so
    /// re-sending what is already in flight would inflate the user's minutes.
    /// But "leave it alone" only holds while a sender still owns it. The moment
    /// this post fails, the accrual it would have gone back to has already
    /// given its time away — the reader was popped, or the app left the
    /// foreground on its way to being reclaimed — so releasing it there is a
    /// hand-back to storage nothing will read again. The failed interval is
    /// recorded durably instead, under the same deterministic `mutationId`,
    /// which is why it can never become a second increment even if a later
    /// drain and a live post race.
    ///
    /// This runs inside the heartbeat's own call frame, which holds the model
    /// for the duration, and reads no state the teardown running beside it
    /// changes.
    private func recordOrphanedIncrement(
        _ post: PendingReadingPost,
        bookId: String,
        chapterId: String,
        sessionId: String,
        repo: any ReaderRepository
    ) async {
        let durable = await repo.enqueueUnpostedReadingSession(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
        )
        // Refused by the outbox as well: still measured, still unrecorded —
        // kept rather than reported as recorded.
        if !durable { accrual.returnUnrecorded(post) }
    }

    // MARK: - Leaving the foreground

    /// Banks and PERSISTS reading time when the app leaves the foreground.
    ///
    /// SwiftUI does not call `.onDisappear` when the app is backgrounded,
    /// suspended, jetsammed, or force-quit, so teardown alone covered only the
    /// view-pop half of durability: a sitting read offline that iOS then
    /// reclaimed from the background died in memory and the reader recorded
    /// zero minutes for a session they really read. This is the same call
    /// ``ReaderModel/onDisappear()`` makes, on the event that actually
    /// precedes an app kill.
    ///
    /// Parking first means the time spent outside the app can never be
    /// credited, and re-offering an interval a later teardown already banked is
    /// a no-op: the outbox row is keyed on a deterministic `mutationId`
    /// (`reading-session:<bookId>:<chapterId>:<sessionId>:<token>`) over a
    /// `@Attribute(.unique)` column.
    public func onEnterBackground() {
        guard case .loaded(let controlsModel) = phase else { return }
        guard let ticket = try? workPermit.begin() else { return }
        // An idle reader is credited only up to their last observed activity,
        // exactly as at teardown.
        let handOff = claimReadingTimeHandOff(
            chapterId: controlsModel.resolvedChapter.chapterId
        )
        guard !handOff.isEmpty else { return }
        runReadingTimeHandOff(handOff, ticket: ticket) { await $0.persistClaimed() }
    }

    /// Restarts measurement when the reader comes back to the foreground.
    ///
    /// The gap itself is never banked — ``ReadingSessionAccrual/resume(at:)``
    /// re-anchors without folding it — so returning credits only the time that
    /// passes from this instant on.
    public func onEnterForeground() {
        guard case .loaded = phase else { return }
        let now = readingClock()
        lastActivityDate = now
        accrual.resume(at: now)
    }

    /// Stops the heartbeat loop.
    public func stopHeartbeats() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    // MARK: - Durable hand-off

    /// Parks the clock and moves every interval the accrual can still hand out
    /// into a ``ReadingTimeHandOff`` — a value that carries the intervals, the
    /// ids, and the repository, and needs nothing else.
    ///
    /// Claiming is synchronous and complete: after this returns the accrual
    /// offers those intervals to no one, so the hand-off is their single sender
    /// (the deployed route adds every delivery it receives,
    /// `book-metrics-repo.ts:111`). The one interval a heartbeat is still
    /// transmitting is deliberately left with it — stealing that would put the
    /// same delta on the wire twice — but everything measured *behind* it comes
    /// along: the bank is on no wire, so claiming it cannot double-transmit,
    /// and leaving it would strand the whole stretch read while a post hung.
    /// When that post finally fails, the accrual gives it up to the heartbeat
    /// rather than re-banking it, and ``sendReadingIncrement(bookId:chapterId:repo:)``
    /// records it durably.
    ///
    /// Parking first means the time that follows — the reader away, the app
    /// outside the foreground — can never be credited, and an idle reader is
    /// credited only up to their last observed activity.
    func claimReadingTimeHandOff(chapterId: String) -> ReadingTimeHandOff {
        let credited = creditableInstant(readingClock())
        accrual.park(at: credited)
        return ReadingTimeHandOff(
            repository: repository,
            bookId: bookId,
            chapterId: chapterId,
            sessionId: readingSessionIdentity,
            claimed: accrual.claimAllForHandOff(at: credited)
        )
    }

    /// Runs `work` on a task that OWNS the hand-off outright.
    ///
    /// Nothing on the path that answers for a claimed interval touches this
    /// model: teardown fires because the reader is being popped, so the model
    /// can be deallocated in the same turn, and a `guard let self` there would
    /// drop intervals already taken out of the bank — measured time, silently
    /// gone. The task captures the hand-off and the permit by value instead, so
    /// it completes whether or not the model survives it.
    ///
    /// The model is consulted once, at the end, and only for what legitimately
    /// needs it: returning time NOTHING would take to the in-memory bank. A
    /// popped reader has no bank, and nothing durable is lost by skipping it.
    func runReadingTimeHandOff(
        _ handOff: ReadingTimeHandOff,
        ticket: UInt64,
        _ work: @escaping @Sendable (ReadingTimeHandOff) async -> [PendingReadingPost]
    ) {
        typealias ReturnUnrecorded = @MainActor @Sendable ([PendingReadingPost]) -> Void
        let returnUnrecorded: ReturnUnrecorded = { [weak self] posts in
            guard let self else { return }
            for post in posts { self.accrual.returnUnrecorded(post) }
        }
        readingTimeHandOffTask = Task { [handOff, workPermit] in
            // Out of account scope: the work is refused, so the time is neither
            // transmitted nor persisted — but it is not thrown away either.
            guard (try? workPermit.validate(ticket)) != nil else {
                return returnUnrecorded(handOff.claimed)
            }
            returnUnrecorded(await work(handOff))
        }
    }
}

/// Shorthand for the accrual's claimed-interval type, which appears in every
/// signature on the hand-off path.
typealias PendingReadingPost = ReadingSessionAccrual.PendingPost
