import Foundation
import CoreKit
import Networking

/// Sole owner of one reader screen's reading-time accounting.
///
/// The reader model delegates open / activity / tick / close to this type, so
/// exactly one object decides how much reading time exists and when it is
/// reported. Nothing else in `ReaderFeature` measures, posts, or persists
/// reading time: the deployed route performs an unconditional
/// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
/// and reads no `Idempotency-Key`, so a second owner measuring the same
/// wall-clock stretch is a second charge on the reader's daily total.
///
/// **What the server actually offers.** `POST /book/me/reading-sessions` has no
/// session identity: it takes an integer `deltaMs` of active reading in
/// 1…3_600_000 and adds it to the account's daily total
/// (`app/app/api/book/me/reading-sessions/route.ts:52,135`). There is nothing to
/// start and nothing to end server-side, and no session id is ever returned. So
/// this controller measures locally and reports increments.
///
/// **How it is built.** Measurement, durability, and the wire come from
/// WP-CONTRACT-03:
/// - ``ReadingSessionAccrual`` measures wall-clock intervals, bounds them to the
///   deployed range, and hands each one to exactly ONE sender at a time;
/// - ``ReadingTimeHandOff`` carries claimed intervals BY VALUE to the repository,
///   so teardown finishes even after its owner is released;
/// - ``ReaderRepository/enqueueUnpostedReadingSession(bookId:chapterId:sessionId:post:)``
///   makes anything the server did not take durable in the SYNC-03 outbox.
///
/// The guarantees below are the reason this type exists, and each is exercised by
/// a test rather than asserted in prose:
///
/// - **Every millisecond is reported at most once.** The accrual's single-flight
///   latch hands an interval to one sender; a heartbeat racing a close cannot
///   send the same milliseconds twice. A repeated `onDisappear` finds nothing
///   left to report (WP-READER-02 item 3b).
/// - **Exactly one end per start.** ``end(ticket:)`` closes a session it opened,
///   once. A second call with nothing measured makes no lifecycle call at all.
/// - **A re-entrant `load()` closes the previous session first.** Lifecycle
///   operations are serialized, so two chapters' reading can never merge into one
///   post and a rapid open/close/open cannot double-count.
/// - **A failed report is not a lost one.** Only what the server accepted is
///   cleared; the rest stays banked under the SAME post identity and is retried
///   verbatim, or made durable in the outbox.
/// - **Idle time is not reading time.** Accrual stops ``inactivityThreshold``
///   seconds after the last reader activity, and resuming activity skips the gap
///   rather than back-filling it.
/// - **Nothing outlives the account scope, and nothing is lost to it.** Every
///   tick re-validates the ``SessionWorkPermit``, and a post without a live
///   ticket is never sent — account A's reading time is never posted with
///   account B's credentials. It is not dropped either: `ReaderModel`'s exit
///   paths call ``end(ticket:)`` with `nil` precisely when the permit refuses
///   to issue a ticket, so the measured interval goes to account A's own
///   outbox instead of dying with the popped reader. The tick loop also exits
///   when its owner is deallocated, so no timer survives the screen that
///   created it.
/// - **Teardown writes survive teardown.** `end` claims the final intervals
///   synchronously and the hand-off runs on a task that owns them by value,
///   because the moment the write must happen is the moment the screen is being
///   released.
/// - **Leaving the foreground is durable before it is networked (CL-018).** The
///   background path holds a background-task assertion, writes every claimed
///   interval to the outbox, and only then posts one live under its row's key —
///   so a process killed mid-POST loses nothing (``ReadingTimeHandOff/persistThenEndSession()``).
/// - **Teardown never cancels a post that is already flying.** ``stopReporting()``
///   cancels the heartbeat *loop*, not the write: the loop hands each post to the
///   (never-cancelled) lifecycle queue rather than awaiting it inside the
///   cancellable tick task. A POST cancelled after the server committed it cannot
///   be told apart from one that was rejected, and on a route with no idempotency
///   key that is how 30 s of reading gets billed as 60 s. `LiveReaderRepository`
///   closes the same hole from the other side: it treats a cancellation in flight
///   as possibly recorded rather than as a rejection.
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

    // MARK: - Lock-screen observation
    //
    // WP-LIVEACTIVITY-01. The hook OBSERVES this controller; it never drives
    // it. Nothing below asks the hook a question, waits for it, or lets its
    // answer change what is measured, posted or persisted — remove the three
    // call sites and the reading-time accounting is bit-for-bit identical.

    /// Where a lock-screen claim would be published. Defaults to the process's
    /// one surface; tests hand in their own so nothing is shared between them.
    var activitySurface: ReadingActivitySurface = .shared

    /// The hook watching this session, once the reader has said what a claim
    /// may state. `nil` until then, and on every surface with nothing installed.
    var activityHook: ReadingActivityHook?

    /// What a claim may say about this session. Set by the reader once the
    /// chapter is on screen; `nil` means nothing may be claimed.
    var activitySubject: ReadingActivityHook.Subject?

    // MARK: - Identity

    /// Identity of THIS controller's accounting, minted once and never shared.
    ///
    /// ``accrual`` numbers its intervals from a counter that restarts at 1 for
    /// every controller, so a durable outbox row keyed on book + chapter + token
    /// repeats across sittings. Anything constant standing in for a missing
    /// server session therefore mints ONE row id for two different intervals: the
    /// second collides with the first, is reported durable, and its measured time
    /// is dropped while being counted as recorded. This value makes that
    /// impossible, including for the window before `startReadingSession` answers.
    private let localSessionId = UUID().uuidString

    /// The identity every reading-session call is made under. Never absent.
    ///
    /// Deliberately this controller's own, never whatever
    /// ``ReaderRepository/startReadingSession(bookId:chapterId:)`` answers with:
    /// the deployed route issues no session identity, so any value a repository
    /// returns is client-minted too — and a repository that returns a CONSTANT
    /// (a preview, a fixture, a future stub) would hand two sittings the same
    /// one, which is exactly the collision ``localSessionId`` exists to prevent.
    var sessionIdentity: String { localSessionId }

    // MARK: - State

    /// Whether this screen is currently accruing reading time.
    private(set) var isAccruing = false

    /// The chapter the current (or most recent) session belongs to.
    private var chapterId: String?

    /// Whether a session has been opened and not yet closed. Guarantees exactly
    /// one end per start: a second `end` with nothing measured makes no call.
    private var hasOpenSession = false

    /// When the reader last did something (scroll, open).
    private var lastActivityDate: Date?

    /// Measured reading time not yet accepted by the server. This is the number
    /// the product reports back as "minutes read", so it only ever holds time
    /// that was actually observed, and only releases time the server confirmed.
    private var accrual = ReadingSessionAccrual()

    private var lifecycleTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?

    /// Interval between reading-time reports. Production is 30 s; tests shorten it.
    var reportInterval: Duration = .seconds(30)

    /// Where the background commit asks iOS for time to finish (CL-018). The
    /// host injects the UIKit assertion; without one the commit runs unasserted.
    var backgroundTask: any ReadingBackgroundTask = NoReadingBackgroundTime()

    /// Measured time the server has not accepted, including any post in flight.
    /// Exposed for tests and diagnostics; never presented as recorded time.
    var unconfirmedMs: Int { accrual.unconfirmedMs }

    /// Every millisecond this session has measured, whether or not the server
    /// has taken it yet. Monotonic.
    ///
    /// Read OUT of the accrual rather than measured again: ``measuring(_:)``
    /// wraps the accrual mutations that fold an interval and adds however much
    /// the accrual itself banked. A display surface that measured its own
    /// elapsed time would be a second owner of reading time, which is precisely
    /// what this type exists to prevent.
    private(set) var measuredMs: Int = 0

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
    /// Banks whatever the previous window earned up to the last *creditable*
    /// instant, then re-anchors at now — so a gap longer than
    /// ``inactivityThreshold`` is skipped instead of being credited
    /// retroactively.
    func markActivity() {
        let instant = now()
        if isAccruing {
            let credited = creditableInstant(instant)
            measuring { $0.observeActivity(at: credited) }
            // The idle stretch between the last activity and now contributes
            // nothing: re-anchor past it rather than folding it in.
            if credited < instant { accrual.resume(at: instant) }
        }
        lastActivityDate = instant
    }

    // MARK: - Lifecycle

    /// Begins accruing reading time for this chapter, closing and reporting
    /// whatever a previous chapter left behind first.
    ///
    /// Safe to call repeatedly: operations are serialized, so a re-entrant
    /// `load()` always closes the previous chapter's session before the new one
    /// starts adding to it.
    func start(ticket: UInt64, chapterId: String) {
        end(ticket: ticket)
        guard (try? workPermit.validate(ticket)) != nil else { return }
        // Measurement begins the moment the chapter is on screen, synchronously.
        // Deferring it behind the lifecycle call would drop every millisecond a
        // reader spends on the first screenful while the round trip completes.
        self.chapterId = chapterId
        hasOpenSession = true
        beginAccruing()
        startTicking(ticket: ticket)
        // Observation only, and after the session is already open: the hook
        // cannot decide whether this session exists.
        if let subject = activitySubject {
            activityHook?.sessionDidStart(
                identity: sessionIdentity, subject: subject, at: now()
            )
        }
        enqueue { controller in
            guard (try? controller.workPermit.validate(ticket)) != nil else { return }
            // The lifecycle call still happens so opening a session is observable
            // and the repository can do its own bookkeeping. Its answer is not
            // adopted as an identity — see ``sessionIdentity``.
            _ = await controller.repository.startReadingSession(
                bookId: controller.bookId, chapterId: chapterId
            )
        }
    }

    /// Closes the session and answers for every measured interval exactly once.
    ///
    /// The final window is banked and CLAIMED synchronously, before the enqueued
    /// work can be delayed by a main-actor hop, because this is called from
    /// `onDisappear` — the screen may be released before the hand-off runs. The
    /// claimed intervals travel by value, so the hand-off completes whether or
    /// not this controller's owner survives it.
    ///
    /// The one interval a heartbeat is still transmitting is deliberately NOT
    /// claimed: the deployed route adds every delivery it receives, so teardown
    /// must not re-send what is already on the wire. Everything measured *behind*
    /// it does come along — that time is on no wire — and when the hanging post
    /// finally fails the accrual gives it up to its sender, which records it
    /// durably instead of returning it to a bank nothing will read again.
    ///
    /// `leavingForeground` is the background path (`onEnterBackground`, CL-018):
    /// a ``ReadingBackgroundHold`` is begun BEFORE anything is claimed or
    /// written and ended exactly once — when the queued commit settles, or by
    /// iOS's expiry handler — and the hand-off writes every claimed interval to
    /// the outbox before any request for it starts
    /// (``ReadingTimeHandOff/persistThenEndSession()``).
    func end(ticket: UInt64?, leavingForeground: Bool = false) {
        let hold = leavingForeground ? ReadingBackgroundHold(beginningWith: backgroundTask) : nil
        stopReporting()
        isAccruing = false
        let shouldEndSession = hasOpenSession
        hasOpenSession = false
        let handOff = claimHandOff()
        guard shouldEndSession || !handOff.isEmpty else {
            hold?.end()
            return
        }

        // Without a live ticket nothing may be TRANSMITTED: the write would be
        // attributed to whichever account is signed in now, and account A's
        // reading time must never be posted with account B's credentials.
        //
        // But it may still be RECORDED. The outbox row is scoped to the account
        // this repository was built for, so persisting it is account A writing
        // account A's own measured time; it drains when account A signs back in.
        // The alternative — holding it in a bank that dies with the popped
        // reader — is a silent loss of reading the user really did, which is the
        // failure this package exists to prevent.
        guard let ticket, (try? workPermit.validate(ticket)) != nil else {
            return persistOutOfScope(handOff, hold: hold)
        }
        enqueue { controller in
            guard (try? controller.workPermit.validate(ticket)) != nil else {
                return controller.persistOutOfScope(handOff, hold: hold)
            }
            let unrecorded: [PendingReadingPost]
            if !shouldEndSession {
                unrecorded = await handOff.persistClaimed()
            } else if hold != nil {
                unrecorded = await handOff.persistThenEndSession()
            } else {
                unrecorded = await handOff.endSessionAndPersist()
            }
            controller.returnUnrecorded(unrecorded)
            hold?.end()
        }
    }

    /// Runs one heartbeat pass through the lifecycle queue and waits for it.
    ///
    /// Exactly the path the periodic tick takes — same queue, same serialization
    /// against a teardown. Callers use it to make the accounting observable
    /// without a wall-clock wait; there is no second reporting path.
    func reportNow(ticket: UInt64) async {
        enqueue { controller in await controller.heartbeat(ticket: ticket) }
        await settle()
    }

    /// Awaits the queued lifecycle work.
    ///
    /// Reporting is asynchronous by nature, so "the post has settled" is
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

    /// Runs an accrual mutation that can FOLD an interval, and records however
    /// much new time the accrual banked because of it.
    ///
    /// Only the folding mutations go through here. Confirming, releasing,
    /// claiming and re-banking move time that was already measured, and running
    /// them through this would count it twice.
    private func measuring<Value>(
        _ body: (inout ReadingSessionAccrual) -> Value
    ) -> Value {
        let before = accrual.unconfirmedMs
        let result = body(&accrual)
        measuredMs += max(0, accrual.unconfirmedMs - before)
        return result
    }

    /// The instant up to which reading may be credited.
    ///
    /// `now` while the reader is active; otherwise the moment the inactivity
    /// grace window closed. A reader who walks away with the app open is billed
    /// for the grace period and not a second more, and the same rule governs
    /// heartbeats and teardown — the watermark simply stops moving.
    private func creditableInstant(_ instant: Date) -> Date {
        guard let lastActivityDate else { return instant }
        return min(instant, lastActivityDate.addingTimeInterval(Self.inactivityThreshold))
    }

    private func beginAccruing() {
        let instant = now()
        isAccruing = true
        lastActivityDate = instant
        // Deliberately does not clear the accrual: time a previous window could
        // not report is still owed to the reader. `resume` re-anchors WITHOUT
        // folding the parked gap, so the stretch between sessions is never
        // credited.
        accrual.resume(at: instant)
    }

    /// Parks the clock and takes every interval the accrual can still hand out
    /// into a value that answers for them on its own.
    private func claimHandOff() -> ReadingTimeHandOff {
        let credited = creditableInstant(now())
        measuring { $0.park(at: credited) }
        return ReadingTimeHandOff(
            repository: repository,
            bookId: bookId,
            chapterId: chapterId ?? "",
            sessionId: sessionIdentity,
            claimed: accrual.claimAllForHandOff(at: credited)
        )
    }

    /// Makes claimed intervals durable WITHOUT transmitting them, for a scope
    /// that is no longer live (sign-out, account A → B).
    ///
    /// Runs on its own task so it survives the reader being released in the same
    /// turn, and consults this controller only to re-bank what the outbox refused.
    private func persistOutOfScope(_ handOff: ReadingTimeHandOff, hold: ReadingBackgroundHold? = nil) {
        guard !handOff.isEmpty else {
            hold?.end()
            return
        }
        enqueue { controller in
            controller.returnUnrecorded(await handOff.persistClaimed())
            hold?.end()
        }
    }

    /// Returns intervals NOTHING would take — neither the server nor the outbox —
    /// to the bank. The time is real and still unrecorded, so it is kept rather
    /// than reported as recorded.
    private func returnUnrecorded(_ posts: [PendingReadingPost]) {
        for post in posts { accrual.returnUnrecorded(post) }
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
                guard (try? self.workPermit.validate(ticket)) != nil else {
                    // A signed-out — or deleted — account may not keep a book
                    // title on the lock screen (WP-ACCOUNT-02). This is the
                    // path a scope change takes while the reader is still
                    // mounted, before any teardown callback arrives.
                    self.activityHook?.sessionDidEnd(
                        identity: self.sessionIdentity, reason: .scopeEnded
                    )
                    return
                }
                // The window closed: a closed window never reports again.
                guard self.isAccruing else { return }
                // The heartbeat *hands the post to the lifecycle queue* instead
                // of awaiting it inside this task. Every teardown cancels this
                // task (`stopReporting()`), and a POST cancelled after the server
                // committed it is indistinguishable from one that was rejected —
                // on a route with no idempotency key, that is how a 30 s window
                // gets restored and re-sent as 60 s. The lifecycle queue is never
                // cancelled, so a post that has started always finishes.
                self.enqueue { controller in
                    await controller.heartbeat(ticket: ticket)
                }
                // Settle before the next tick so posts cannot pile up behind a
                // slow network. `self` is held only for this await, never across
                // the sleep, so the loop still dies with its owner.
                await self.lifecycleTask?.value
                // Unknown is not stale-forever: a claim nothing has confirmed
                // inside the bound is withdrawn rather than left on the lock
                // screen stating a session that may no longer exist.
                self.activityHook?.evaluate(at: self.now())
            }
        }
    }

    /// One heartbeat pass: measure, post, and only then release the time.
    ///
    /// The accrual — not the tick count — decides how much time is real, so a
    /// tick that arrives late (a slow network, a suspended app) credits only what
    /// was measured. Time the server does not accept stays banked under the same
    /// post identity, so it is neither lost nor counted twice; while this pass is
    /// in flight the accrual hands that interval to no one else.
    private func heartbeat(ticket: UInt64) async {
        guard (try? workPermit.validate(ticket)) != nil else { return }
        let instant = now()
        let credited = creditableInstant(instant)
        // An idle reader stops the clock at their last observed activity, so the
        // idle tail is never counted — but whatever was genuinely read before it
        // is still flushed rather than held until teardown.
        if credited < instant { measuring { $0.park(at: credited) } }
        let claimed = measuring { $0.beginPost(at: credited) }
        // The hook is told what the accrual now knows, whether or not there is
        // anything to send: a session that measured nothing is exactly the one
        // whose claim must be allowed to go stale.
        notifyActivityOfMeasurement(at: instant)
        guard let post = claimed else { return }

        let chapter = chapterId ?? ""
        let identity = sessionIdentity
        let accepted = await repository.postReadingHeartbeat(
            bookId: bookId, chapterId: chapter, sessionId: identity, post: post
        )
        if accepted {
            accrual.confirmPost(post.token)
        } else if let orphaned = accrual.releasePost(post.token) {
            // A hand-off already emptied the accrual, so releasing this interval
            // back into the bank would hand it to storage nothing will read
            // again. Record it durably instead, under the same deterministic
            // `mutationId`, which is why it can never become a second increment
            // even if a later drain and a live post race.
            let durable = await repository.enqueueUnpostedReadingSession(
                bookId: bookId, chapterId: chapter, sessionId: identity, post: orphaned
            )
            if !durable { accrual.returnUnrecorded(orphaned) }
        }
    }

    /// Hands the hook the measurement the accrual just made. Observation only.
    private func notifyActivityOfMeasurement(at instant: Date) {
        activityHook?.sessionDidMeasure(
            identity: sessionIdentity,
            measuredSeconds: measuredMs / 1000,
            at: instant
        )
    }

    /// Re-offers this session's claim after the reader learned something a
    /// claim needs — the book's own name, which arrives with the manifest and
    /// therefore after the session has already opened.
    ///
    /// Not a second trigger: the hook still claims a session at most once, so
    /// this changes nothing for a session that is already on the lock screen.
    func refreshActivityClaim() {
        guard hasOpenSession, let subject = activitySubject else { return }
        activityHook?.sessionDidStart(
            identity: sessionIdentity, subject: subject, at: now()
        )
    }

    /// Withdraws this session's lock-screen claim, if it made one.
    ///
    /// Called by the reader's exit paths, which are the only places that know
    /// whether a close is the END of the sitting or the pause half of a
    /// background round trip. ``end(ticket:)`` cannot tell them apart, and a
    /// claim withdrawn on backgrounding would take the Activity away at exactly
    /// the moment the lock screen is what the reader is looking at.
    func endActivity(reason: ReadingActivityEndReason) {
        activityHook?.sessionDidEnd(identity: sessionIdentity, reason: reason)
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
