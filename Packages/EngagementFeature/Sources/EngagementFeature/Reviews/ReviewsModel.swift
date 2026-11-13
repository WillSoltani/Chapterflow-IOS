import SwiftUI
import Observation
import Models
import CoreKit

// MARK: - ReviewsModel

/// Observable view model for the Reviews tab and session flow.
///
/// Owns the full review-session state machine:
///
/// ```
///  idle → loading → loaded (due cards) → session → done
///                 ├→ empty     (server says nothing is due)
///                 ├→ offline   (nothing cached to show yet)
///                 └→ error     (the load itself failed)
/// ```
///
/// Those last three are deliberately separate: "no cards due" and "we could not
/// load your cards" are opposite facts and must never render alike.
///
/// `offline` and `error` are reserved for a load with **nothing behind it**. Once
/// a deck has loaded it is retained: a refresh that fails leaves the hero on
/// screen and reports the failure in ``refreshFailure`` instead, and a refresh in
/// flight never replaces a loaded deck with skeletons. A transient 500 must not
/// turn "12 cards due today" into "we couldn't load your cards" (AGENTS §15) —
/// the same rule ``NotebookModel`` already follows in this package.
@Observable
@MainActor
public final class ReviewsModel {

    // MARK: Dependency

    private let repository: ReviewsRepository
    private let analytics: any AnalyticsClient
    private let workPermit: SessionWorkPermit
    @ObservationIgnored private var gradeTask: Task<Void, Never>?

    // MARK: Load state

    public enum LoadState: Sendable {
        case idle
        case loading
        /// The server answered. `dueCount` is the server's count, never reduced
        /// by a grade it has not acknowledged. It is the length of one page, so
        /// `dueCompleteness` says whether it is everything due or only a floor;
        /// the hub never shows a floor as the total.
        case loaded(dueCount: Int, nextDue: Date?, dueCompleteness: ReviewsDueCompleteness)
        /// Offline with nothing cached: the deck is unknown, not empty.
        case offline
        case error(AppError)
    }

    public var loadState: LoadState = .idle

    /// The last deck the server actually answered with, retained so a failed
    /// refresh has something to keep showing. `nil` until one has loaded.
    private var retainedDueCount: Int?
    private var retainedNextDue: Date?
    private var retainedDueCompleteness: ReviewsDueCompleteness = .unknown

    /// Whether a deck is on screen that a failure must not erase.
    private var hasLoadedDeck: Bool { retainedDueCount != nil }

    /// A refresh that failed over a deck that is still on screen. Rendered as an
    /// inline banner above the retained hero; the hero stays. `nil` when there is
    /// nothing to retain — that case is ``LoadState/offline``/``LoadState/error``
    /// and owns the whole screen.
    public private(set) var refreshFailure: AppError?

    /// A refresh is in flight over content that is already on screen. Drives the
    /// control's disabled state; it must never draw skeletons.
    public private(set) var isRefreshing = false

    // MARK: Session state

    public enum SessionState: Sendable, Equatable {
        /// Not in a session.
        case inactive
        /// Showing the front of the current card.
        case front
        /// Card flipped — back visible, grade buttons active.
        case back
        /// The cards this session could ask have all been graded.
        ///
        /// `reviewed` counts every card graded in the session, across
        /// continuations. `dueCompleteness` is what the read that supplied the
        /// last page proved: only ``ReviewsDueCompleteness/exact`` means nothing
        /// due was left unasked, so only it may say "All caught up". Otherwise
        /// more cards are (or may be) due and ``continueSession()`` reaches them.
        case done(reviewed: Int, dueCompleteness: ReviewsDueCompleteness)
    }

    public var sessionState: SessionState = .inactive

    /// Why a tap on "Start Review Session" could not open one.
    ///
    /// The server's due count and the cards a reader can actually be *asked* are
    /// two different numbers: a card graded here and not yet acknowledged stays
    /// in the count (it is still owed) but is withheld from the session (asking
    /// it again would grade it twice). When every due card is withheld, the tap
    /// has no session to open — and reporting that as a completed session of
    /// zero cards is a state the hub renders as nothing at all. This says which
    /// of the two it is, so the hub can say so.
    public enum SessionUnavailable: Sendable, Equatable {
        /// Every due card is graded on this device and waiting to sync.
        case gradesWaitingToSync(count: Int)
        /// Nothing in the deck is answerable right now — the cards the server
        /// counts have already been answered here, and their new schedules have
        /// not been read back yet.
        case nothingToAnswer
    }

    public private(set) var sessionUnavailable: SessionUnavailable?

    /// How many cards a session would actually be able to ask, from the last deck
    /// this model applied. Drives the CTA: a control that cannot do anything must
    /// not present itself as ready (AGENTS §3, §14).
    public private(set) var reviewableCardCount: Int = 0

    // MARK: Session data

    private var sessionCards: [FsrsCard] = []
    private var sessionIndex: Int = 0

    /// Every card graded in this session, across continuations. A continuation
    /// never offers one of these again, even if a re-read still lists it.
    private var gradedThisSession: Set<String> = []
    /// What the read that supplied ``sessionCards`` proved about its figure.
    private var sessionDueCompleteness: ReviewsDueCompleteness = .unknown

    /// Why the last tap on Continue found nothing to ask.
    public enum ContinueProblem: Sendable, Equatable {
        /// The server still reports due cards, but every one it sent is graded
        /// here and waiting to sync (or graded in this session already). The
        /// rest are reachable once those grades land.
        case nothingAnswerableYet
        /// The re-read failed. Nothing changed; the reader can try again.
        case couldNotLoad
    }

    /// A continuation re-read is in flight.
    public private(set) var isContinuing = false
    /// Why Continue could not move on. `nil` while it can, or has.
    public private(set) var continueProblem: ContinueProblem?

    /// The card currently under review (nil between cards or when the session is inactive).
    public var currentCard: FsrsCard? {
        guard case .front = sessionState else {
            if case .back = sessionState { return sessionCards[safe: sessionIndex] }
            return nil
        }
        return sessionCards[safe: sessionIndex]
    }

    /// Progress through the session: (completed, total).
    public var sessionProgress: (Int, Int) {
        (sessionIndex, sessionCards.count)
    }

    public var isLoading: Bool {
        if case .loading = loadState { return true }
        return false
    }

    // MARK: Sync-truth surfaces

    /// Grades made on this device that the server has not acknowledged.
    public private(set) var pendingGradeCount: Int = 0
    /// Grades held after the terminal retry ceiling: not draining, not lost.
    public private(set) var heldGradeCount: Int = 0
    /// Review grades queued by a build that predated account scoping.
    ///
    /// DEVICE-GLOBAL: the legacy table carries no account, which is exactly why
    /// the rows are held rather than replayed under whoever is signed in. Copy
    /// derived from this number says "on this device" and never "your grades".
    public private(set) var legacyHeldGradeCount: Int = 0
    /// The rendered deck came from the on-device cache, not a fresh read.
    public private(set) var isShowingCachedDeck = false
    public private(set) var isGrading = false
    public private(set) var gradeError: AppError?
    /// The last grade could not be recorded anywhere. Nothing was saved.
    public private(set) var lastGradeWasNotSaved = false

    // MARK: Init

    public init(
        repository: ReviewsRepository,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        analytics: any AnalyticsClient = NoopAnalyticsClient()
    ) {
        self.repository = repository
        self.workPermit = workPermit
        self.analytics = analytics
    }

    // MARK: - Load

    /// Loads the due-card count for the hub view.
    public func load() {
        guard case .idle = loadState else { return }
        guard let ticket = try? workPermit.begin() else { return }
        Task { await fetch(ticket: ticket) }
    }

    public func refresh() async {
        guard let ticket = try? workPermit.begin() else { return }
        await fetch(forceRefresh: true, ticket: ticket)
    }

    private func fetch(forceRefresh: Bool = false, ticket: UInt64) async {
        try? workPermit.commit(ticket) {
            // Skeletons are for a screen with nothing on it. A refresh over a
            // loaded deck leaves the hero exactly where it is.
            if hasLoadedDeck {
                isRefreshing = true
            } else {
                loadState = .loading
            }
        }
        do {
            let deck = try await repository.fetchDueCards(forceRefresh: forceRefresh)
            try workPermit.commit(ticket) {
                isRefreshing = false
                refreshFailure = nil
                applyLoaded(deck)
            }
        } catch where error.isCancellation {
            try? workPermit.commit(ticket) { isRefreshing = false }
            return
        } catch AppError.offline {
            // Nothing cached anywhere: say the deck is unknown, never that it is
            // empty — unless a deck is already on screen, which stays.
            recordLoadFailure(.offline, fallback: .offline, ticket: ticket)
        } catch {
            let appError = AppError(from: error)
            recordLoadFailure(appError, fallback: .error(appError), ticket: ticket)
        }
    }

    /// Applies a failed load without ever erasing a deck the reader can see.
    ///
    /// With a retained deck the failure becomes an inline banner and the hero is
    /// left alone; the repository still holds the deck and could still render it,
    /// so replacing it with a full-screen failure would discard valid content
    /// (AGENTS §15). With nothing retained, the failure owns the screen.
    private func recordLoadFailure(_ error: AppError, fallback: LoadState, ticket: UInt64) {
        try? workPermit.commit(ticket) {
            isRefreshing = false
            if let dueCount = retainedDueCount {
                refreshFailure = error
                loadState = .loaded(
                    dueCount: dueCount, nextDue: retainedNextDue, dueCompleteness: retainedDueCompleteness
                )
            } else {
                refreshFailure = nil
                loadState = fallback
            }
        }
    }

    /// Puts a deck the server (or the cache standing in for it) answered with
    /// on the hub, figure and completeness together.
    private func applyLoaded(_ deck: ReviewsDeck) {
        let nextDue = deck.nextDueDate()
        retainedDueCount = deck.dueCount
        retainedNextDue = nextDue
        retainedDueCompleteness = deck.dueCompleteness
        loadState = .loaded(dueCount: deck.dueCount, nextDue: nextDue, dueCompleteness: deck.dueCompleteness)
        apply(deck)
    }

    private func apply(_ deck: ReviewsDeck) {
        pendingGradeCount = deck.pendingGradeCount
        heldGradeCount = deck.heldGradeCount
        legacyHeldGradeCount = deck.legacyHeldGradeCount
        isShowingCachedDeck = deck.isFromCache
        reviewableCardCount = deck.dueCards().count
        // The reason a session could not start no longer holds once there is
        // something to ask again.
        if reviewableCardCount > 0 { sessionUnavailable = nil }
    }

    // MARK: - Session lifecycle

    /// Starts a review session with the currently cached due cards.
    ///
    /// A card whose grade is still queued is withheld from the queue — the
    /// reader is not asked it twice — but it stays counted as pending, so it is
    /// honestly outstanding rather than quietly gone.
    ///
    /// When that leaves nothing to ask, the session does not "complete" zero
    /// cards: ``sessionUnavailable`` says which case it is and the hub renders
    /// it. `.done(reviewed: 0)` presents no cover and no message, so the reader
    /// would tap an enabled button and watch nothing happen.
    public func startSession() {
        guard let ticket = try? workPermit.begin() else { return }
        Task {
            do {
                let deck = try await repository.fetchDueCards()
                let due = deck.dueCards()
                guard !due.isEmpty else {
                    try workPermit.commit(ticket) {
                        apply(deck)
                        sessionUnavailable = deck.pendingGradeCount > 0
                            ? .gradesWaitingToSync(count: deck.pendingGradeCount)
                            : .nothingToAnswer
                    }
                    return
                }
                try workPermit.commit(ticket) {
                    apply(deck)
                    sessionUnavailable = nil
                    sessionCards = due
                    sessionIndex = 0
                    gradedThisSession = []
                    sessionDueCompleteness = deck.dueCompleteness
                    continueProblem = nil
                    sessionState = .front
                }
            } catch where error.isCancellation {
                return
            } catch AppError.offline {
                recordLoadFailure(.offline, fallback: .offline, ticket: ticket)
            } catch {
                let appError = AppError(from: error)
                recordLoadFailure(appError, fallback: .error(appError), ticket: ticket)
            }
        }
    }

    /// Flips the current card to reveal the back.
    public func revealBack() {
        guard case .front = sessionState else { return }
        sessionState = .back
    }

    /// Grades the current card and advances to the next.
    ///
    /// The session advances once the grade is **durable** — confirmed by the
    /// server, or journaled under this account for replay. It does not advance
    /// when nothing could be saved: that is a failure the reader must see, not
    /// a card silently consumed.
    public func grade(_ gradeValue: FSRSGrade) {
        guard case .back = sessionState,
              let card = sessionCards[safe: sessionIndex],
              !isGrading,
              let ticket = try? workPermit.begin() else { return }

        let capturedCard  = card
        let capturedGrade = gradeValue
        isGrading = true
        gradeError = nil
        lastGradeWasNotSaved = false
        gradeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let receipt = try await repository.gradeCard(capturedCard, grade: capturedGrade)
                let pending = await repository.pendingGradeCount()
                let held = await repository.heldGradeCount()
                try workPermit.commit(ticket) {
                    isGrading = false
                    pendingGradeCount = pending
                    heldGradeCount = held
                    switch receipt.durability {
                    case .confirmed, .pendingSync:
                        gradedThisSession.insert(capturedCard.cardId)
                        advanceSession(ticket: ticket)
                    case .notDurable:
                        lastGradeWasNotSaved = true
                    }
                }
            } catch where error.isCancellation {
                return
            } catch {
                try? workPermit.commit(ticket) {
                    isGrading = false
                    gradeError = AppError(from: error)
                }
            }
        }
    }

    private func advanceSession(ticket: UInt64) {
        sessionIndex += 1
        if sessionIndex >= sessionCards.count {
            analytics.track(.reviewCompleted(reviewed: sessionCards.count))
            sessionState = .done(reviewed: gradedThisSession.count, dueCompleteness: sessionDueCompleteness)
            Task { await fetch(forceRefresh: true, ticket: ticket) }
        } else {
            sessionState = .front
        }
    }

    /// Reaches the due cards the finished page did not hold.
    ///
    /// Re-reads page 1, never the server's `nextCursor`: a cursor whose anchor
    /// card is no longer due falls back to a stored offset
    /// (`_lib/list-pagination-core.ts:157-161`), and once grades have landed that
    /// offset skips due cards. Page 1 after grading is the next page: the server
    /// has rescheduled what it received, and ``ReviewsDeck/dueCards(now:)``
    /// withholds what it has not (pending) or has but not yet read back
    /// (awaiting schedule). A card graded earlier in this session is withheld as
    /// well, so a stale re-read can never ask the same card twice.
    ///
    /// Offered only from a done state that is not exact. When the re-read leaves
    /// nothing to ask, the session stays done and says why
    /// (``continueProblem``) instead of opening an empty page.
    public func continueSession() {
        guard case .done(let reviewed, let completeness) = sessionState,
              completeness != .exact,
              !isContinuing,
              let ticket = try? workPermit.begin() else { return }
        isContinuing = true
        continueProblem = nil
        Task {
            do {
                let deck = try await repository.fetchDueCards(forceRefresh: true)
                let graded = gradedThisSession
                let next = deck.dueCards().filter { !graded.contains($0.cardId) }
                try workPermit.commit(ticket) {
                    isContinuing = false
                    applyLoaded(deck)
                    // Closed while the read was on the wire: nothing to resume.
                    guard case .done = sessionState else { return }
                    guard !next.isEmpty else {
                        sessionState = .done(reviewed: reviewed, dueCompleteness: deck.dueCompleteness)
                        if deck.dueCompleteness != .exact { continueProblem = .nothingAnswerableYet }
                        return
                    }
                    sessionCards = next
                    sessionIndex = 0
                    sessionDueCompleteness = deck.dueCompleteness
                    sessionState = .front
                }
            } catch where error.isCancellation {
                try? workPermit.commit(ticket) { isContinuing = false }
            } catch {
                try? workPermit.commit(ticket) {
                    isContinuing = false
                    continueProblem = .couldNotLoad
                }
            }
        }
    }

    // MARK: - Preview seeding (internal — same module only)

    func seedForPreview(
        loadState: LoadState,
        refreshFailure: AppError? = nil,
        pendingGradeCount: Int = 0,
        heldGradeCount: Int = 0,
        legacyHeldGradeCount: Int = 0,
        isShowingCachedDeck: Bool = false,
        reviewableCardCount: Int = 0,
        sessionUnavailable: SessionUnavailable? = nil
    ) {
        self.reviewableCardCount = reviewableCardCount
        self.sessionUnavailable = sessionUnavailable
        self.loadState = loadState
        if case .loaded(let dueCount, let nextDue, let completeness) = loadState {
            retainedDueCount = dueCount
            retainedNextDue = nextDue
            retainedDueCompleteness = completeness
        }
        self.refreshFailure = refreshFailure
        self.pendingGradeCount = pendingGradeCount
        self.heldGradeCount = heldGradeCount
        self.legacyHeldGradeCount = legacyHeldGradeCount
        self.isShowingCachedDeck = isShowingCachedDeck
    }

    /// Ends the session and returns to the hub.
    public func endSession() {
        gradeTask?.cancel()
        gradeTask = nil
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) {
            sessionState = .inactive
            sessionCards = []
            sessionIndex = 0
            gradedThisSession = []
            sessionDueCompleteness = .unknown
            isContinuing = false
            continueProblem = nil
            isGrading = false
            gradeError = nil
            lastGradeWasNotSaved = false
        }
    }
}

// MARK: - AppError bridge

private extension AppError {
    init(from error: Error) {
        if let appError = error as? AppError {
            self = appError
        } else {
            self = .server(code: "unknown", message: error.localizedDescription, requestId: nil)
        }
    }
}

// MARK: - Safe subscript

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
