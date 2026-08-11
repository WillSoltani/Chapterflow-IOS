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
        /// by a grade it has not acknowledged.
        case loaded(dueCount: Int, nextDue: Date?)
        /// Offline with nothing cached: the deck is unknown, not empty.
        case offline
        case error(AppError)
    }

    public var loadState: LoadState = .idle

    // MARK: Session state

    public enum SessionState: Sendable, Equatable {
        /// Not in a session.
        case inactive
        /// Showing the front of the current card.
        case front
        /// Card flipped — back visible, grade buttons active.
        case back
        /// Session complete.
        case done(reviewed: Int)
    }

    public var sessionState: SessionState = .inactive

    // MARK: Session data

    private var sessionCards: [FsrsCard] = []
    private var sessionIndex: Int = 0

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
            loadState = .loading
        }
        do {
            let deck = try await repository.fetchDueCards(forceRefresh: forceRefresh)
            let nextDue = deck.nextDueDate()
            try workPermit.commit(ticket) {
                loadState = .loaded(dueCount: deck.dueCount, nextDue: nextDue)
                apply(deck)
            }
        } catch is CancellationError {
            return
        } catch AppError.offline {
            // No cached deck: say the deck is unknown, never that it is empty.
            try? workPermit.commit(ticket) {
                loadState = .offline
            }
        } catch {
            try? workPermit.commit(ticket) {
                loadState = .error(AppError(from: error))
            }
        }
    }

    private func apply(_ deck: ReviewsDeck) {
        pendingGradeCount = deck.pendingGradeCount
        heldGradeCount = deck.heldGradeCount
        isShowingCachedDeck = deck.isFromCache
    }

    // MARK: - Session lifecycle

    /// Starts a review session with the currently cached due cards.
    ///
    /// A card whose grade is still queued is withheld from the queue — the
    /// reader is not asked it twice — but it stays counted as pending, so it is
    /// honestly outstanding rather than quietly gone.
    public func startSession() {
        guard let ticket = try? workPermit.begin() else { return }
        Task {
            do {
                let deck = try await repository.fetchDueCards()
                let due = deck.dueCards()
                guard !due.isEmpty else {
                    try workPermit.commit(ticket) {
                        apply(deck)
                        sessionState = .done(reviewed: 0)
                    }
                    return
                }
                try workPermit.commit(ticket) {
                    apply(deck)
                    sessionCards = due
                    sessionIndex = 0
                    sessionState = .front
                }
            } catch is CancellationError {
                return
            } catch AppError.offline {
                try? workPermit.commit(ticket) {
                    loadState = .offline
                }
            } catch {
                try? workPermit.commit(ticket) {
                    loadState = .error(AppError(from: error))
                }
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
                        advanceSession(ticket: ticket)
                    case .notDurable:
                        lastGradeWasNotSaved = true
                    }
                }
            } catch is CancellationError {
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
            sessionState = .done(reviewed: sessionCards.count)
            Task { await fetch(forceRefresh: true, ticket: ticket) }
        } else {
            sessionState = .front
        }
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
