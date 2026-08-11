import Foundation
import Models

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
    public let dueCount: Int

    /// Cards graded on this device that the server has not acknowledged yet.
    /// Durable: these ids come from the shared mutation journal, not memory.
    public let pendingCardIDs: Set<String>

    /// Cards whose queued grade crossed the terminal retry ceiling. Held for
    /// recovery — counted and surfaced, never deleted, never retried silently.
    public let heldCardIDs: Set<String>

    /// `true` when the deck came from the on-device cache rather than a fresh
    /// server read, so the UI can label it instead of implying it is current.
    public let isFromCache: Bool

    public init(
        cards: [FsrsCard],
        dueCount: Int,
        pendingCardIDs: Set<String> = [],
        heldCardIDs: Set<String> = [],
        isFromCache: Bool = false
    ) {
        self.cards = cards
        self.dueCount = dueCount
        self.pendingCardIDs = pendingCardIDs
        self.heldCardIDs = heldCardIDs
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
    /// A card in ``heldCardIDs`` is NOT withheld: its grade stopped retrying,
    /// so hiding it would strand the card forever. It comes back around and a
    /// fresh grade queues a fresh attempt.
    public func dueCards(now: Date = Date()) -> [FsrsCard] {
        cards.filter { card in
            card.isDue(now: now) && !pendingCardIDs.contains(card.cardId)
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
        /// replayed. The card carried here is a local projection, not truth.
        case pendingSync
        /// There was nowhere durable to record the grade and the server did not
        /// accept it. Nothing was saved; the caller must not report success.
        case notDurable
    }

    /// Server-authoritative card when ``durability`` is ``Durability/confirmed``;
    /// otherwise the local FSRS projection of what the grade would schedule.
    public let card: FsrsCard
    public let durability: Durability

    public init(card: FsrsCard, durability: Durability) {
        self.card = card
        self.durability = durability
    }

    /// Whether the server has agreed to this grade.
    public var isConfirmed: Bool { durability == .confirmed }
}
