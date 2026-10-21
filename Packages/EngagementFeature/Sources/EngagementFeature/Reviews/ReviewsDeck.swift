import Foundation
import Models

// MARK: - ReviewsDueCompleteness

/// Whether a due figure is the whole of what is due, or only the part the server
/// sent.
///
/// `GET /book/me/reviews` answers with ONE page (20 cards by default,
/// `me/reviews/route.ts:13-14`) and its `count` is that page's length
/// (`:68-71`, `:87`), never the total due. So the number on a page is exact only
/// when the server said nothing follows it. Otherwise it is a floor: "at least
/// this many".
public enum ReviewsDueCompleteness: String, Codable, Sendable, Equatable {
    /// The read proved it saw every due card: `hasMore == false`, or `hasMore`
    /// absent and fewer cards than the page size came back.
    case exact
    /// The server reported more due cards after this page (or sent a full page
    /// without saying either way). The figure is a lower bound.
    case lowerBound
    /// Nothing proves either: a deck cached before this fact was recorded. Never
    /// treated as exact.
    case unknown

    /// The page size `Endpoints.getReviews()` gets: it sends no `limit`, so the
    /// route's default applies (`me/reviews/route.ts:13`, `REVIEWS_DEFAULT_PAGE_SIZE = 20`).
    public static let serverDefaultPageSize = 20

    /// What one due-mode read proves about its own figure.
    ///
    /// `hasMore` is the server's answer when it gave one. When it did not (an
    /// older body, or a malformed value), a page shorter than the page size can
    /// only mean the list ran out; a full one says nothing, so it is a floor.
    public static func of(
        hasMore: Bool?,
        cardsReturned: Int,
        pageSize: Int = serverDefaultPageSize
    ) -> ReviewsDueCompleteness {
        switch hasMore {
        case .some(true): return .lowerBound
        case .some(false): return .exact
        case .none: return cardsReturned < pageSize ? .exact : .lowerBound
        }
    }
}

// MARK: - ReviewsDeck

/// The review deck as the app may honestly present it.
///
/// The distinction this type exists to carry: **what the server has agreed to**
/// versus **what this device has queued**. `cards` and `dueCount` are server
/// truth and are never rewritten by a grade the server has not acknowledged —
/// a locally advanced schedule would silently retire a card from the due count
/// and tell the reader "all caught up" about work the server never received.
///
/// A graded-but-unacknowledged card is therefore still *in* the deck; it is
/// listed in ``pendingCardIDs`` so the UI can say "waiting to sync" instead of
/// either re-asking the question or quietly dropping it.
public struct ReviewsDeck: Sendable {

    /// Server-authoritative cards, in server order. Never locally rescheduled.
    public let cards: [FsrsCard]

    /// The server's due count. Never decremented by an unacknowledged grade.
    ///
    /// It is the length of the page the server sent, so it is the whole due
    /// figure only when ``dueCompleteness`` is ``ReviewsDueCompleteness/exact``.
    public let dueCount: Int

    /// Whether ``dueCount`` is everything due or only a floor. Carried from the
    /// server read that produced the deck, through the account-scoped cache.
    public let dueCompleteness: ReviewsDueCompleteness

    /// Cards graded on this device that the server has not acknowledged yet.
    /// Durable: these ids come from the shared mutation journal, not memory.
    public let pendingCardIDs: Set<String>

    /// Cards whose queued grade crossed the terminal retry ceiling. Held for
    /// recovery — counted and surfaced, never deleted, never retried silently.
    public let heldCardIDs: Set<String>

    /// Cards graded on this device whose grade the server has **applied** but
    /// whose new schedule has not been read back yet.
    ///
    /// The shared dispatcher discards the grade response, so the only way to
    /// learn a confirmed card's next-due date is a fresh deck read. Until that
    /// read lands, these cards are withheld from ``dueCards()`` — re-asking a
    /// question the server has already recorded an answer for would double-grade
    /// it — but they are NOT counted as pending: nothing is owed to the server.
    public let awaitingScheduleCardIDs: Set<String>

    /// Review grades queued by a build that predated account scoping.
    ///
    /// DEVICE-GLOBAL, not this account's: the legacy `PendingReviewGrade` table
    /// carries no `userId`, which is precisely why the rows are held instead of
    /// replayed. Any copy derived from this number must therefore say "on this
    /// device" and must never say "your N grades" — that would show account B
    /// the depth of account A's old queue.
    public let legacyHeldGradeCount: Int

    /// `true` when the deck came from the on-device cache rather than a fresh
    /// server read, so the UI can label it instead of implying it is current.
    public let isFromCache: Bool

    public init(
        cards: [FsrsCard],
        dueCount: Int,
        dueCompleteness: ReviewsDueCompleteness = .unknown,
        pendingCardIDs: Set<String> = [],
        heldCardIDs: Set<String> = [],
        awaitingScheduleCardIDs: Set<String> = [],
        legacyHeldGradeCount: Int = 0,
        isFromCache: Bool = false
    ) {
        self.cards = cards
        self.dueCount = dueCount
        self.dueCompleteness = dueCompleteness
        self.pendingCardIDs = pendingCardIDs
        self.heldCardIDs = heldCardIDs
        self.awaitingScheduleCardIDs = awaitingScheduleCardIDs
        self.legacyHeldGradeCount = legacyHeldGradeCount
        self.isFromCache = isFromCache
    }

    /// Grades this device is still holding for the server.
    public var pendingGradeCount: Int { pendingCardIDs.count }

    /// Grades held after the terminal retry ceiling. Not lost, not draining.
    public var heldGradeCount: Int { heldCardIDs.count }

    /// The cards the reader can actually be asked, in unchanged server order.
    ///
    /// A card whose grade is *in flight* is withheld, so the reader is never
    /// asked the same question twice while the server is answering — it stays
    /// counted in ``pendingGradeCount`` rather than dropped.
    ///
    /// A card in ``awaitingScheduleCardIDs`` is withheld too, for the opposite
    /// reason: the server already applied its grade, so this deck's copy of it
    /// is simply out of date.
    ///
    /// A card in ``heldCardIDs`` is NOT withheld: its grade stopped retrying,
    /// so hiding it would strand the card forever. It comes back around and a
    /// fresh grade queues a fresh attempt.
    public func dueCards(now: Date = Date()) -> [FsrsCard] {
        cards.filter { card in
            card.isDue(now: now)
                && !pendingCardIDs.contains(card.cardId)
                && !awaitingScheduleCardIDs.contains(card.cardId)
        }
    }

    /// The soonest future due date across the deck, if any.
    public func nextDueDate(now: Date = Date()) -> Date? {
        cards.compactMap(\.dueDate).filter { $0 > now }.sorted().first
    }
}

// MARK: - ReviewGradeReceipt

/// What actually happened to a grade the reader just made.
///
/// Returned instead of a bare card so no caller can mistake a locally projected
/// schedule for one the server agreed to.
public struct ReviewGradeReceipt: Sendable {

    public enum Durability: String, Sendable, Equatable {
        /// The server accepted the grade and returned the authoritative card.
        case confirmed
        /// The grade is durably journaled under this account and will be
        /// replayed. No card is carried: only the server schedules it.
        case pendingSync
        /// There was nowhere durable to record the grade and the server did not
        /// accept it. Nothing was saved; the caller must not report success.
        case notDurable
    }

    /// The server-authoritative card, when one was actually read back.
    ///
    /// `nil` under every ``Durability/pendingSync`` and ``Durability/notDurable``
    /// receipt, and for a grade the shared dispatcher applied: it discards the
    /// response body, so the card's new schedule is genuinely unknown here until
    /// the next deck read. The app computes no schedule of its own — displaying a
    /// made-up next-due date as though the server had sent it is exactly the
    /// dishonesty this type exists to prevent.
    public let card: FsrsCard?
    public let durability: Durability

    public init(card: FsrsCard?, durability: Durability) {
        self.card = card
        self.durability = durability
    }

    /// Whether the server has agreed to this grade.
    public var isConfirmed: Bool { durability == .confirmed }
}
