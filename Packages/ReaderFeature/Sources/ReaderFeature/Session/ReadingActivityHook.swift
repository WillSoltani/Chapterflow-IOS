import Foundation

/// Decides when the lock screen may claim a reading session, and when it must
/// stop claiming it.
///
/// This is a HOOK, not an owner. ``ReadingSessionController`` remains the sole
/// owner of the reading session (WP-READTIME-01): this type measures nothing,
/// starts nothing, ends nothing and posts nothing. It is told what the session
/// already did — it began, it measured this much, it ended, this instant is now
/// — and its only output is a call on ``ReadingActivityPresenting``. Remove it
/// and the reading-time accounting is bit-for-bit unchanged.
///
/// The rules it enforces are the honest-state doctrine written down:
///
/// - **One claim per session.** A claim is requested once per session identity
///   and never again, so a chapter reload, a retry, or a background/foreground
///   round trip cannot leave two Activities describing one sitting.
/// - **A claim names what it knows.** Without a resolvable book identity for the
///   book being read, no claim is made at all. A lock screen that cannot say
///   what you are reading says nothing rather than naming the wrong book.
/// - **Consent is asked every time.** The claim is not made when Live Activities
///   are switched off for the app. This is the shipped iOS setting read live,
///   not a new preference.
/// - **A claim ends with its session.** Session end, and account-scope end —
///   sign-out or account deletion — both withdraw it. WP-ACCOUNT-02 flagged Live
///   Activities as the one remaining surface where a deleted account's book
///   title could still be drawn; this is where that is closed.
/// - **Unknown is not stale-forever.** A session that stops confirming measured
///   reading is withdrawn at ``stalenessBound`` rather than left claiming
///   forever, and every published state carries a `staleDate` so the system
///   stops believing it even while this process is suspended.
/// - **A hook may not publish into a session that is not its own.** Every call
///   carries the session identity and is dropped unless it matches the live
///   claim — the WP-EXT-02 round-4 lesson, applied to a surface that outlives
///   the screen that created it.
@MainActor
final class ReadingActivityHook {

    /// What a claim would say about the session, fixed for its lifetime.
    struct Subject: Sendable, Equatable {
        let bookId: String
        /// The book as the reader itself knows it, from the manifest it already
        /// fetched. `nil` until that answer arrives, which is why the surface
        /// keeps a fallback: the App Group card the reader was continuing from.
        var book: ReadingActivityBookIdentity?
        let chapterNumber: Int
        let chapterTitle: String
    }

    /// How long a claim survives without a confirmation of measured reading.
    ///
    /// Generous next to the 30 s report interval and the 60 s inactivity grace:
    /// a reader who turns one page in a quarter of an hour keeps their Activity.
    /// A reader who stopped — or a process that was killed mid-session — does
    /// not, because after this there is nothing left that can be confirmed.
    static let defaultStalenessBound: TimeInterval = 15 * 60

    // MARK: - Collaborators

    private let surface: ReadingActivitySurface
    private let stalenessBound: TimeInterval

    /// How far through the chapter the reader says it is. Read from the reader,
    /// never computed here — the reader owns its own progress.
    var chapterProgress: @MainActor () -> Double = { 0 }

    // MARK: - State

    /// The session whose claim is currently on the lock screen.
    private(set) var liveIdentity: String?
    /// Every identity that has already been claimed once, so a session cannot
    /// be claimed a second time after its claim was withdrawn.
    private var claimedIdentities: Set<String> = []
    /// The last instant at which measured reading confirmed the live claim.
    private var lastConfirmed: Date?
    /// Measured seconds at the last confirmation, so a repeated report of the
    /// same total is correctly read as "nothing was confirmed".
    private var lastConfirmedSeconds: Int = 0

    // MARK: - Init

    init(
        surface: ReadingActivitySurface,
        stalenessBound: TimeInterval = ReadingActivityHook.defaultStalenessBound
    ) {
        self.surface = surface
        self.stalenessBound = stalenessBound
    }

    // MARK: - Observation points

    /// The session opened, or re-opened after a background round trip.
    func sessionDidStart(identity: String, subject: Subject, at instant: Date) {
        // A live claim for THIS session is not re-requested. It is either still
        // believable — in which case it is refreshed — or it has gone stale
        // while the process was suspended, in which case it is withdrawn.
        if liveIdentity == identity {
            evaluate(at: instant)
            guard liveIdentity == identity else { return }
            publishProgress(identity: identity, seconds: lastConfirmedSeconds, at: instant)
            return
        }
        // A different session is starting: the previous one is over.
        if let previous = liveIdentity {
            withdraw(identity: previous, reason: .sessionEnded)
        }
        // Exactly once per session. A session whose claim has already been
        // withdrawn — ended, or gone stale — does not get a second one.
        guard !claimedIdentities.contains(identity) else { return }
        guard let presenter = surface.presenter else { return }
        // Consent, read live, every time.
        guard presenter.areActivitiesPermitted else { return }
        // A claim that cannot name its book is not made. The reader's own
        // manifest wins when it has arrived; otherwise the account's published
        // continue-reading card answers, and if neither can name the book then
        // nothing is claimed rather than a wrong title being drawn.
        guard let book = subject.book ?? surface.bookIdentity(subject.bookId) else { return }

        claimedIdentities.insert(identity)
        liveIdentity = identity
        lastConfirmed = instant
        lastConfirmedSeconds = 0
        presenter.present(ReadingActivityClaim(
            sessionIdentity: identity,
            bookId: subject.bookId,
            bookTitle: book.title,
            bookEmoji: book.emoji,
            bookColor: book.color,
            chapterNumber: subject.chapterNumber,
            chapterTitle: subject.chapterTitle,
            streakAtRisk: surface.streakAtRisk(),
            staleDate: instant.addingTimeInterval(stalenessBound)
        ))
    }

    /// The session's ONE owner measured this much reading in total.
    ///
    /// Only an increase confirms the claim. A report that carries the same
    /// total as the last one is a session that measured nothing since — an idle
    /// reader, or a screen nobody is looking at — and it must not hold the
    /// staleness bound open.
    func sessionDidMeasure(identity: String, measuredSeconds: Int, at instant: Date) {
        guard liveIdentity == identity else { return }
        evaluate(at: instant)
        guard liveIdentity == identity else { return }
        if measuredSeconds > lastConfirmedSeconds {
            lastConfirmed = instant
            lastConfirmedSeconds = measuredSeconds
        }
        publishProgress(identity: identity, seconds: lastConfirmedSeconds, at: instant)
    }

    /// The session, or the account scope it belonged to, is over.
    func sessionDidEnd(identity: String, reason: ReadingActivityEndReason) {
        guard liveIdentity == identity else { return }
        withdraw(identity: identity, reason: reason)
    }

    /// Withdraws the live claim if nothing has confirmed it inside the bound.
    func evaluate(at instant: Date) {
        guard let identity = liveIdentity, let lastConfirmed else { return }
        guard instant.timeIntervalSince(lastConfirmed) >= stalenessBound else { return }
        withdraw(identity: identity, reason: .stale)
    }

    // MARK: - Internals

    private func publishProgress(identity: String, seconds: Int, at instant: Date) {
        guard let presenter = surface.presenter else { return }
        presenter.update(ReadingActivityProgress(
            sessionIdentity: identity,
            elapsedSeconds: seconds,
            chapterProgress: chapterProgress(),
            streakAtRisk: surface.streakAtRisk(),
            staleDate: (lastConfirmed ?? instant).addingTimeInterval(stalenessBound)
        ))
    }

    private func withdraw(identity: String, reason: ReadingActivityEndReason) {
        liveIdentity = nil
        lastConfirmed = nil
        lastConfirmedSeconds = 0
        surface.presenter?.end(sessionIdentity: identity, reason: reason)
    }
}
