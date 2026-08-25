import CryptoKit
import Foundation

/// A compact, Codable snapshot of the user's current reading state.
///
/// Written by the main app (via ``SharedStateWriter``) and read by widget/extension
/// targets via ``SharedStateReader``. All fields decode leniently — missing or
/// unrecognised values fall back to sane defaults, so older-schema snapshots never
/// crash a widget.
public struct SharedAppStateSnapshot: Codable, Sendable, Equatable {
    /// Current reading streak in calendar days.
    public var streakDays: Int
    /// The user's longest streak ever recorded.
    public var longestStreak: Int
    /// Streak shields the user currently holds.
    public var streakShieldsHeld: Int
    /// True when the streak is > 0, no reading has happened today, and it is past 8 pm local time.
    public var streakAtRisk: Bool
    /// The `bookId` of the most-recently-read book, or nil if none.
    public var continueBookId: String?
    /// Human-readable title of the continue-reading book.
    public var continueBookTitle: String?
    /// Emoji glyph of the book cover (rendered client-side, no network needed).
    public var continueBookCoverEmoji: String?
    /// Hex/CSS colour string for the cover gradient background.
    public var continueBookCoverColor: String?
    /// Which staged cover asset this book's artwork is, or nil when the app has
    /// no cached cover for it. Names an asset in ``WidgetArtworkStore``; it is
    /// never a URL the widget could fetch (D2-WIDGET-ARTWORK).
    ///
    /// **Set by the writer, not by the publisher** (WP-COVER-03).
    /// ``SharedStateWriter/flush()`` overwrites whatever a caller put here with
    /// what that publish actually staged — nil when it staged nothing. So this
    /// field never names an asset the slot does not hold, and a publisher such
    /// as `EngagementRepository.publishSharedState`, whose dashboard contract
    /// carries only an emoji and a colour, does not have to know about covers
    /// at all.
    public var continueBookArtworkFingerprint: String?
    /// Chapter number the user was last reading.
    public var continueChapterNumber: Int?
    /// Overall book-completion fraction (0–1): completedChapters / totalChapters.
    public var continueProgress: Double?
    /// Number of FSRS review cards currently due.
    public var dueReviewCount: Int
    /// The user's daily reading goal in minutes (one of 10 / 20 / 30).
    public var dailyGoalMinutes: Int
    /// Minutes read today (for computing the goal-ring fraction in widgets).
    public var goalProgressMinutes: Int
    /// Wall-clock timestamp of the last write (used by widgets to detect staleness).
    public var lastUpdated: Date

    public init(
        streakDays: Int = 0,
        longestStreak: Int = 0,
        streakShieldsHeld: Int = 0,
        streakAtRisk: Bool = false,
        continueBookId: String? = nil,
        continueBookTitle: String? = nil,
        continueBookCoverEmoji: String? = nil,
        continueBookCoverColor: String? = nil,
        continueBookArtworkFingerprint: String? = nil,
        continueChapterNumber: Int? = nil,
        continueProgress: Double? = nil,
        dueReviewCount: Int = 0,
        dailyGoalMinutes: Int = DailyGoalStore.defaultGoalMinutes,
        goalProgressMinutes: Int = 0,
        lastUpdated: Date = .distantPast
    ) {
        self.streakDays = streakDays
        self.longestStreak = longestStreak
        self.streakShieldsHeld = streakShieldsHeld
        self.streakAtRisk = streakAtRisk
        self.continueBookId = continueBookId
        self.continueBookTitle = continueBookTitle
        self.continueBookCoverEmoji = continueBookCoverEmoji
        self.continueBookCoverColor = continueBookCoverColor
        self.continueBookArtworkFingerprint = continueBookArtworkFingerprint
        self.continueChapterNumber = continueChapterNumber
        self.continueProgress = continueProgress
        self.dueReviewCount = dueReviewCount
        self.dailyGoalMinutes = dailyGoalMinutes
        self.goalProgressMinutes = goalProgressMinutes
        self.lastUpdated = lastUpdated
    }

    // MARK: - Codable (tolerant: missing keys use defaults instead of throwing)

    private enum CodingKeys: String, CodingKey {
        case streakDays, longestStreak, streakShieldsHeld, streakAtRisk
        case continueBookId, continueBookTitle
        case continueBookCoverEmoji, continueBookCoverColor
        case continueBookArtworkFingerprint
        case continueChapterNumber, continueProgress
        case dueReviewCount, dailyGoalMinutes, goalProgressMinutes, lastUpdated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        streakDays          = (try? c.decode(Int.self, forKey: .streakDays))          ?? 0
        longestStreak       = (try? c.decode(Int.self, forKey: .longestStreak))       ?? 0
        streakShieldsHeld   = (try? c.decode(Int.self, forKey: .streakShieldsHeld))   ?? 0
        streakAtRisk        = (try? c.decode(Bool.self, forKey: .streakAtRisk))        ?? false
        continueBookId      = try? c.decode(String.self, forKey: .continueBookId)
        continueBookTitle   = try? c.decode(String.self, forKey: .continueBookTitle)
        continueBookCoverEmoji  = try? c.decode(String.self, forKey: .continueBookCoverEmoji)
        continueBookCoverColor  = try? c.decode(String.self, forKey: .continueBookCoverColor)
        continueBookArtworkFingerprint = try? c.decode(
            String.self, forKey: .continueBookArtworkFingerprint
        )
        continueChapterNumber   = try? c.decode(Int.self,    forKey: .continueChapterNumber)
        continueProgress        = try? c.decode(Double.self, forKey: .continueProgress)
        dueReviewCount      = (try? c.decode(Int.self, forKey: .dueReviewCount))      ?? 0
        dailyGoalMinutes    = (try? c.decode(Int.self, forKey: .dailyGoalMinutes))    ?? DailyGoalStore.defaultGoalMinutes
        goalProgressMinutes = (try? c.decode(Int.self, forKey: .goalProgressMinutes)) ?? 0
        lastUpdated         = (try? c.decode(Date.self, forKey: .lastUpdated))         ?? .distantPast
    }

    // MARK: - Continue-reading identity

    /// The identity of the continue-reading card as ONE value.
    ///
    /// The card is six separate `UserDefaults` keys plus, when there is real
    /// artwork, a file. They are written one after another by a process the
    /// system may suspend between any two writes, and read by a DIFFERENT
    /// process that can look at any moment in between. Without something that
    /// binds them, a widget could pair the title it read after a write with the
    /// cover it read before one, and render a book that does not exist.
    ///
    /// So the writer commits this digest LAST, and the reader recomputes it
    /// from what it actually read. A mismatch means the values do not belong to
    /// one another, and the honest answer is no card at all — never a new title
    /// over an old cover.
    ///
    /// `nil` when there is no continue-reading book to identify.
    public var continueIdentityStamp: String? {
        guard let bookId = continueBookId else { return nil }
        let canonical = [
            bookId,
            continueBookTitle ?? "",
            continueBookCoverEmoji ?? "",
            continueBookCoverColor ?? "",
            continueBookArtworkFingerprint ?? "",
            continueChapterNumber.map(String.init) ?? "",
            continueProgress.map { String(format: "%.6f", $0) } ?? "",
        ].joined(separator: "\u{1F}")
        return Self.digest(of: canonical)
    }

    /// The staged artwork this card claims, or `nil` when it claims none.
    ///
    /// Read by the publish-time prune: a slot holding anything else is emptied,
    /// so the previous book's cover cannot be read under this book's title.
    /// Since WP-COVER-03 filled in ``continueBookArtworkFingerprint``, this is
    /// non-nil exactly when the publish staged a cover.
    ///
    /// Internal: it names ``WidgetArtworkIdentity``, which stays inside this
    /// module — the producer hands over ``StagedWidgetCover`` and never names
    /// an identity of its own.
    var continueArtworkIdentity: WidgetArtworkIdentity? {
        guard let bookId = continueBookId, let fingerprint = continueBookArtworkFingerprint else {
            return nil
        }
        return WidgetArtworkIdentity(bookId: bookId, fingerprint: fingerprint)
    }

    /// Forgets the continue-reading card, keeping the streak and goal fields
    /// that are not part of it. Used when the card fails its own stamp.
    mutating func dropContinueIdentity() {
        continueBookId = nil
        continueBookTitle = nil
        continueBookCoverEmoji = nil
        continueBookCoverColor = nil
        continueBookArtworkFingerprint = nil
        continueChapterNumber = nil
        continueProgress = nil
    }

    static func digest(of canonical: String) -> String {
        SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: - Derived

    /// Fraction of the daily goal met today (0–1, capped at 1).
    public var goalFraction: Double {
        guard dailyGoalMinutes > 0 else { return 0 }
        return min(1.0, Double(goalProgressMinutes) / Double(dailyGoalMinutes))
    }

    /// True once the user has hit or exceeded their daily goal today.
    public var isDailyGoalMet: Bool { goalFraction >= 1.0 }

    /// Whether this snapshot contains a valid continue-reading entry.
    public var hasContinueReading: Bool { continueBookId != nil }
}
