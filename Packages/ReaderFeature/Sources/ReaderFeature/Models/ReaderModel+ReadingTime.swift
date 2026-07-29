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
        let accepted = await repo.postReadingHeartbeat(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
        )
        if accepted {
            accrual.confirmPost(post.token)
        } else {
            accrual.releasePost(post.token)
        }
    }

    /// Stops the heartbeat loop.
    public func stopHeartbeats() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    /// Moves every unconfirmed increment into the SYNC-03 outbox.
    ///
    /// Called once on teardown. Each interval is claimed under the accrual's
    /// single-flight latch and only discarded from the bank AFTER the outbox
    /// reports it durable, so an increment is owned by exactly one of the two —
    /// never both (which the non-idempotent route would double-count,
    /// `book-metrics-repo.ts:111`) and never neither.
    ///
    /// An interval still being transmitted by a heartbeat is deliberately left
    /// alone: `beginPost` answers `nil` for it, and stealing it would put the
    /// same delta on the wire twice.
    func bankUnconfirmedReadingTimeDurably(
        bookId: String,
        chapterId: String,
        sessionId: String?,
        at instant: Date
    ) async {
        while let pending = accrual.beginPost(at: instant) {
            let durable = await repository.enqueueUnpostedReadingSession(
                bookId: bookId,
                chapterId: chapterId,
                sessionId: sessionId,
                post: pending
            )
            guard durable else {
                // Could not persist it: keep it banked rather than pretend it
                // was recorded.
                accrual.releasePost(pending.token)
                return
            }
            accrual.discardPost(pending.token)
        }
    }
}
