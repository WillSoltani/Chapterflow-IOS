import Foundation
import CoreKit

/// Sole owner of one reader screen's reading-time accounting.
///
/// The reader model delegates open / tick / close to this type so exactly one
/// object decides how much reading time exists and when it is reported.
///
/// **What the server actually offers.** `POST /book/me/reading-sessions` has no
/// session identity: it takes a `deltaMs` of active reading and adds it to the
/// account's daily total (see
/// ``Endpoints/postReadingSessionEvent(bookId:deltaMs:occurredAt:)`` for the
/// verified contract). There is nothing to start and nothing to end, and
/// no session id is ever returned. This controller therefore accounts time
/// locally and reports deltas; the invariants below are about that accounting,
/// and each one is exercised by a test rather than asserted in prose:
///
/// - **Every millisecond is reported at most once.** A report claims its delta
///   from ``unreportedMs`` *before* awaiting the write, so a heartbeat racing a
///   close cannot send the same milliseconds twice. A repeated `onDisappear`
///   finds nothing left to report (WP-READER-02 item 3b).
/// - **A failed report is not a lost one.** Only what the repository says the
///   server recorded is deducted; the rest stays pending and rides along with the
///   next report.
/// - **Idle time is not reading time.** Accrual stops ``inactivityThreshold``
///   seconds after the last reader activity, and resuming activity skips the gap
///   rather than back-filling it.
/// - **Nothing outlives the account scope.** Every tick re-validates the
///   ``SessionWorkPermit``, and a report without a live ticket is held rather
///   than sent — account A's reading time is never posted with account B's
///   credentials. The tick loop also exits when its owner is deallocated, so no
///   timer survives the screen that created it.
/// - **Teardown writes survive teardown.** `end` banks the final window
///   synchronously and the report runs on a task that holds this controller
///   strongly, because the moment the write must happen is the moment the screen
///   is being released.
/// - **Teardown never cancels a report that is already flying.** `stopReporting()`
///   cancels the heartbeat *loop*, not the write: the loop hands each report to
///   the (never-cancelled) lifecycle queue rather than awaiting it inside the
///   cancellable tick task. A POST cancelled after the server committed it cannot
///   be told apart from one that was rejected, so restoring its delta on a route
///   with no idempotency key is how 30 s of reading gets billed as 60 s.
///   ``ReaderRepository/reportReadingTime(bookId:deltaMs:occurredAt:)`` closes the
///   same hole from the other side: it answers "possibly recorded" for a
///   cancellation rather than "rejected".
///
/// Known gap, recorded rather than papered over: time still pending when the
/// screen is released — because the last report was rejected — is dropped rather
/// than queued through the SYNC-03 outbox. The route accepts no idempotency key
/// (verified in the deployed handler: it reads `bookId`, `deltaMs` and
/// `occurredAt` and nothing else), so a replay whose response was lost after the
/// server committed it would bill the same minutes twice. Silently inflating a
/// reader's minutes is a worse lie than losing the tail of one window, so the
/// delta is held in memory only. Closing this needs a server-side dedupe key.
/// Reading *position*, which is the durability requirement, is persisted
/// separately and is unaffected.
@MainActor
final class ReadingSessionController {

    /// Seconds of reader inactivity after which time stops accruing.
    /// Avoids counting idle time (e.g. the reader walked away with the app open).
    nonisolated static let inactivityThreshold: TimeInterval = 60

    // MARK: - Dependencies

    private let bookId: String
    private let repository: any ReaderRepository
    private let workPermit: SessionWorkPermit
    /// Wall-clock seam for activity accounting. Tests inject a controllable clock
    /// so accrual and inactivity suppression are provable without waiting a real
    /// minute.
    var now: @Sendable () -> Date

    // MARK: - State

    /// Whether this screen is currently accruing reading time.
    private(set) var isAccruing = false
    /// When the reader last did something (scroll, open).
    private var lastActivityDate: Date?
    /// The instant up to which reading time has already been counted.
    private var accountedUntil: Date?
    /// Accrued milliseconds the server has not confirmed recording.
    private(set) var unreportedMs = 0

    private var lifecycleTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?

    /// Interval between reading-time reports. Production is 30 s; tests shorten it.
    var reportInterval: Duration = .seconds(30)

    // MARK: - Init

    init(
        bookId: String,
        repository: any ReaderRepository,
        workPermit: SessionWorkPermit,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.bookId = bookId
        self.repository = repository
        self.workPermit = workPermit
        self.now = now
    }

    // MARK: - Activity

    /// Records reader activity so time keeps accruing.
    ///
    /// Banks whatever the previous window earned first, then moves the watermark
    /// to now — so a gap longer than ``inactivityThreshold`` is skipped instead of
    /// being credited retroactively.
    func markActivity() {
        accrueActiveTime()
        let instant = now()
        lastActivityDate = instant
        if isAccruing, let accounted = accountedUntil, instant > accounted {
            accountedUntil = instant
        }
    }

    // MARK: - Lifecycle

    /// Begins accruing reading time for this screen, reporting anything a
    /// previous chapter left behind first.
    ///
    /// Safe to call repeatedly: operations are serialized, so a re-entrant
    /// `load()` always reports the previous chapter's time before the new one
    /// starts adding to it — two chapters' reading can never merge into one
    /// report, and a rapid open/close/open cannot double-count.
    func start(ticket: UInt64) {
        closeAccrualWindow()
        enqueue { controller in
            await controller.report(ticket: ticket)
            guard (try? controller.workPermit.validate(ticket)) != nil else { return }
            controller.beginAccruing()
            controller.startTicking(ticket: ticket)
        }
    }

    /// Stops accruing and reports the reader's time exactly once.
    ///
    /// The final window is banked synchronously, before the enqueued report can
    /// be delayed by a main-actor hop, because this is called from `onDisappear`
    /// — the screen may be released before the report runs.
    func end(ticket: UInt64?) {
        closeAccrualWindow()
        enqueue { controller in
            await controller.report(ticket: ticket)
        }
    }

    /// Awaits the queued lifecycle work.
    ///
    /// Reporting is asynchronous by nature, so "the report has settled" is
    /// otherwise only observable by sleeping and hoping. Tests await this to make
    /// the accounting assertions exact rather than timing-dependent.
    func settle() async {
        await lifecycleTask?.value
    }

    /// Stops the reporting loop. Idempotent.
    func stopReporting() {
        tickTask?.cancel()
        tickTask = nil
    }

    // MARK: - Accrual

    /// Banks the elapsed active time and stops accruing.
    private func closeAccrualWindow() {
        stopReporting()
        accrueActiveTime()
        isAccruing = false
    }

    private func beginAccruing() {
        let instant = now()
        isAccruing = true
        lastActivityDate = instant
        // Deliberately does not reset `unreportedMs`: time a previous window
        // could not report is still owed to the reader.
        accountedUntil = instant
    }

    /// Moves the accounting watermark forward over the currently-active window.
    ///
    /// The window ends at the earlier of now and
    /// `lastActivity + inactivityThreshold`, which is what keeps an idle reader
    /// from accruing: once the grace period is spent, the watermark stops moving.
    private func accrueActiveTime() {
        guard isAccruing,
              let lastActivity = lastActivityDate,
              let accounted = accountedUntil else { return }
        let activeUntil = min(now(), lastActivity.addingTimeInterval(Self.inactivityThreshold))
        guard activeUntil > accounted else { return }
        let elapsedMs = Int((activeUntil.timeIntervalSince(accounted) * 1000).rounded(.down))
        guard elapsedMs > 0 else { return }
        unreportedMs += elapsedMs
        accountedUntil = activeUntil
    }

    // MARK: - Reporting

    /// Starts the periodic reporting loop for the current accrual window.
    private func startTicking(ticket: UInt64) {
        stopReporting()
        guard isAccruing else { return }
        let interval = reportInterval
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                // The owner is gone: the loop must not outlive the screen.
                guard let self else { return }
                // The account scope changed (sign-out / A→B): stop, never post.
                guard (try? self.workPermit.validate(ticket)) != nil else { return }
                // The window closed: a closed window never reports again.
                guard self.isAccruing else { return }
                // The heartbeat *hands the report to the lifecycle queue* instead
                // of awaiting it inside this task. Every teardown cancels this
                // task (`stopReporting()`), and a POST cancelled after the server
                // committed it is indistinguishable from one that was rejected —
                // on a route with no idempotency key, that is how a 30 s window
                // gets restored and re-sent as 60 s. The lifecycle queue is never
                // cancelled, so a report that has started always finishes.
                self.enqueue { controller in
                    await controller.report(ticket: ticket)
                }
                // Settle before the next tick so reports cannot pile up behind a
                // slow network. `self` is held only for this await, never across
                // the sleep, so the loop still dies with its owner.
                await self.lifecycleTask?.value
            }
        }
    }

    /// Reports whatever active reading time has accrued and is not yet recorded.
    ///
    /// The delta is claimed before the write and only the confirmed part is
    /// dropped, which is what makes the accounting exactly-once under a heartbeat
    /// racing a close. What counts as confirmed is the repository's call: a
    /// request cancelled in flight answers "possibly recorded", so it is dropped
    /// rather than restored and re-sent.
    private func report(ticket: UInt64?) async {
        accrueActiveTime()
        guard unreportedMs >= ReadingTimeLimits.minDeltaMs else { return }
        // Without a live ticket the write would be attributed to whichever
        // account is signed in now — hold the time rather than credit the wrong
        // reader.
        guard let ticket, (try? workPermit.validate(ticket)) != nil else { return }

        let delta = min(unreportedMs, ReadingTimeLimits.maxDeltaMs)
        unreportedMs -= delta
        let recorded = await repository.reportReadingTime(
            bookId: bookId,
            deltaMs: delta,
            occurredAt: now()
        )
        // Whatever the server did not record is still owed and rides along with
        // the next report.
        unreportedMs += delta - min(max(recorded, 0), delta)
    }

    /// Serializes lifecycle operations so they can never interleave.
    ///
    /// The task captures `self` **strongly** on purpose. These operations are the
    /// reader's teardown writes, and `onDisappear` is delivered in the same pass
    /// that releases the model — a weak capture would resolve to `nil` on exactly
    /// the exit path the writes exist for. The retain lasts only until the queued
    /// operation finishes, so it cannot leak.
    private func enqueue(_ operation: @escaping @MainActor (ReadingSessionController) async -> Void) {
        let previous = lifecycleTask
        lifecycleTask = Task { @MainActor [self] in
            await previous?.value
            await operation(self)
        }
    }
}
