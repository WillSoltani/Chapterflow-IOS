import CryptoKit
import Foundation

// MARK: - App Group keys

/// Shared key namespace used by both ``SharedStateWriter`` and ``SharedStateReader``.
///
/// Declared here, beside the key layout that writes them (``SharedAppStateSnapshot/write(to:)``).
public enum SharedStateKeys {
    public static let streakDays          = "shared.streakDays"
    public static let longestStreak       = "shared.longestStreak"
    public static let streakShieldsHeld   = "shared.streakShieldsHeld"
    public static let streakAtRisk        = "shared.streakAtRisk"
    public static let dueReviewCount      = "shared.dueReviewCount"
    public static let dailyGoalMinutes    = "shared.dailyGoalMinutes"
    public static let goalProgressMinutes = "shared.goalProgressMinutes"
    public static let continueBookId          = "shared.continueBookId"
    public static let continueBookTitle       = "shared.continueBookTitle"
    public static let continueBookCoverEmoji  = "shared.continueBookCoverEmoji"
    public static let continueBookCoverColor  = "shared.continueBookCoverColor"
    public static let continueBookArtworkFingerprint = "shared.continueBookArtworkFingerprint"
    public static let continueChapterNumber   = "shared.continueChapterNumber"
    public static let continueProgress        = "shared.continueProgress"
    public static let lastUpdated             = "shared.lastUpdated"
    /// Commits the continue-reading card. Written last, so a reader that
    /// arrives mid-write finds it disagreeing with the fields around it — see
    /// ``SharedAppStateSnapshot/continueIdentityStamp``.
    public static let continueIdentityStamp   = "shared.continueIdentityStamp"
    /// The fields the last publish could not vouch for — see ``SharedAppStateUnknownField``.
    public static let unknownFields           = "shared.unknownFields"
    /// The ``AccountFingerprint`` of the account whose session wrote the
    /// snapshot (WP-ID-01B). Removed FIRST and written LAST by every flush —
    /// see ``SharedStateWriter`` — and read through ``SharedSnapshotOwnership``.
    public static let ownerStamp              = "shared.ownerStamp"

    /// Every key ``SharedStateWriter`` can write.
    ///
    /// An account erasure removes this list, so it has to BE the list: a
    /// `shared.` key declared above and left out here would survive a deletion
    /// that told the user the device was cleared, and the widget that reads it
    /// would go on rendering the deleted account's data.
    /// `AppGroupSurfaceGuardTests` fails when the two disagree.
    public static let all: [String] = [
        streakDays,
        longestStreak,
        streakShieldsHeld,
        streakAtRisk,
        dueReviewCount,
        dailyGoalMinutes,
        goalProgressMinutes,
        continueBookId,
        continueBookTitle,
        continueBookCoverEmoji,
        continueBookCoverColor,
        continueChapterNumber,
        continueProgress,
        continueBookArtworkFingerprint,
        lastUpdated,
        continueIdentityStamp,
        unknownFields,
        ownerStamp,
    ]
}

// MARK: - SharedAppStateSnapshot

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
    /// The fields this publish could NOT vouch for (W0-ENGAGE02).
    ///
    /// Unknown is not zero. A field named here was not confirmed by the server
    /// for the account that published it, so its value above (0, or nil) is a
    /// placeholder no reader may state. ``SharedStateWriter`` removes such a
    /// field's key and lists it under ``SharedStateKeys/unknownFields``.
    public var unknownFields: Set<SharedAppStateUnknownField>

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
        lastUpdated: Date = .distantPast,
        unknownFields: Set<SharedAppStateUnknownField> = []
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
        self.unknownFields = unknownFields
    }

    // MARK: - Codable (tolerant: missing keys use defaults instead of throwing)

    private enum CodingKeys: String, CodingKey {
        case streakDays, longestStreak, streakShieldsHeld, streakAtRisk
        case continueBookId, continueBookTitle
        case continueBookCoverEmoji, continueBookCoverColor
        case continueBookArtworkFingerprint
        case continueChapterNumber, continueProgress
        case dueReviewCount, dailyGoalMinutes, goalProgressMinutes, lastUpdated
        case unknownFields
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
        // A name this build does not know is dropped: it can only widen what
        // is unknown for a newer writer, never claim a value.
        unknownFields = Set(
            ((try? c.decode([String].self, forKey: .unknownFields)) ?? [])
                .compactMap(SharedAppStateUnknownField.init(rawValue:))
        )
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

    /// The due-card total the server confirmed, or `nil` when it is unknown.
    public var confirmedDueReviewCount: Int? {
        unknownFields.contains(.dueReviewCount) ? nil : dueReviewCount
    }

    /// Today's measured minutes, or `nil` when they are unknown.
    public var confirmedGoalProgressMinutes: Int? {
        unknownFields.contains(.goalProgressMinutes) ? nil : goalProgressMinutes
    }

    /// Fraction of the daily goal met today (0–1, capped at 1). Zero when
    /// today's minutes are unknown — see ``confirmedGoalProgressMinutes``.
    public var goalFraction: Double {
        guard dailyGoalMinutes > 0, let progress = confirmedGoalProgressMinutes else { return 0 }
        return min(1.0, Double(progress) / Double(dailyGoalMinutes))
    }

    /// True once the user has hit or exceeded their daily goal today.
    public var isDailyGoalMet: Bool { goalFraction >= 1.0 }

    /// Whether this snapshot contains a valid continue-reading entry.
    public var hasContinueReading: Bool { continueBookId != nil }
}

// MARK: - Unknown fields (W0-ENGAGE02)

/// A snapshot field the publisher could not vouch for.
///
/// App Group representation, per field, while it is unknown: its key is
/// ABSENT, and its raw value is listed in the string array stored under
/// ``SharedStateKeys/unknownFields``.
public enum SharedAppStateUnknownField: String, Codable, Sendable, CaseIterable {
    /// `shared.dueReviewCount` absent: no server total (`/me/reviews?mode=stats`).
    case dueReviewCount
    /// `shared.goalProgressMinutes` absent: today's minutes not measured.
    case goalProgressMinutes
    /// Every `shared.continue*` key and the identity stamp absent. Distinct
    /// from "no book", which carries no marker.
    case continueReading
}

// MARK: - The session seal a write commits under (W0-ENGAGE02)

/// The boundary of the session that asked for a write.
///
/// ``SharedStateWriter`` checks it at FLUSH time and performs the App Group
/// write inside ``commitWrite(_:)``, so a scope that ends between a publish
/// and its (debounced, chained) flush writes nothing — the permit check and
/// the write are one committed step, not a check followed by an `await`.
/// `EngagementFeature` adapts its `SessionWorkPermit` ticket to this; the
/// protocol lives here because `Persistence` does not depend on `CoreKit`.
public protocol SharedStateWriteSeal: Sendable {
    /// Whether a write could still commit. Once `false`, never `true` again.
    func isOpen() -> Bool
    /// Runs `write` only while the session is open, atomically with respect to
    /// its closing, and returns whether it ran.
    func commitWrite(_ write: () -> Void) -> Bool
}

// MARK: - Key layout

extension SharedAppStateSnapshot {
    /// Writes every key of this snapshot into `defaults`. Called only by
    /// ``SharedStateWriter``, inside the commit of the publish that owns it.
    func write(to defaults: UserDefaults) {
        defaults.set(streakDays, forKey: SharedStateKeys.streakDays)
        defaults.set(longestStreak, forKey: SharedStateKeys.longestStreak)
        defaults.set(streakShieldsHeld, forKey: SharedStateKeys.streakShieldsHeld)
        defaults.set(streakAtRisk, forKey: SharedStateKeys.streakAtRisk)
        // Unknown is an absent key, never a 0 a reader could state.
        defaults.set(confirmedDueReviewCount, forKey: SharedStateKeys.dueReviewCount)
        defaults.set(dailyGoalMinutes, forKey: SharedStateKeys.dailyGoalMinutes)
        defaults.set(confirmedGoalProgressMinutes, forKey: SharedStateKeys.goalProgressMinutes)
        defaults.set(continueBookId, forKey: SharedStateKeys.continueBookId)
        defaults.set(continueBookTitle, forKey: SharedStateKeys.continueBookTitle)
        defaults.set(continueBookCoverEmoji, forKey: SharedStateKeys.continueBookCoverEmoji)
        defaults.set(continueBookCoverColor, forKey: SharedStateKeys.continueBookCoverColor)
        defaults.set(
            continueBookArtworkFingerprint,
            forKey: SharedStateKeys.continueBookArtworkFingerprint
        )
        defaults.set(continueChapterNumber, forKey: SharedStateKeys.continueChapterNumber)
        defaults.set(continueProgress, forKey: SharedStateKeys.continueProgress)
        defaults.set(lastUpdated.timeIntervalSince1970, forKey: SharedStateKeys.lastUpdated)
        Self.writeUnknownFields(unknownFields, to: defaults)
        // LAST, always — this is the commit. Every write above is visible to
        // the widget process the instant it lands, so until this agrees with
        // them the card they form is one the reader refuses.
        defaults.set(continueIdentityStamp, forKey: SharedStateKeys.continueIdentityStamp)
    }

    /// The stored unknown-field list, sorted so equal sets store equal arrays;
    /// removed when nothing is unknown.
    static func writeUnknownFields(_ fields: Set<SharedAppStateUnknownField>, to defaults: UserDefaults) {
        let names = fields.map(\.rawValue).sorted()
        defaults.set(names.isEmpty ? nil : names, forKey: SharedStateKeys.unknownFields)
    }

    /// Writes today's measured minutes and drops their unknown marker, leaving
    /// every other key as it is (the goal-only update).
    static func writeMeasuredGoalProgress(_ minutes: Int, to defaults: UserDefaults) {
        defaults.set(minutes, forKey: SharedStateKeys.goalProgressMinutes)
        var unknown = Set((defaults.stringArray(forKey: SharedStateKeys.unknownFields) ?? [])
            .compactMap(SharedAppStateUnknownField.init(rawValue:)))
        unknown.remove(.goalProgressMinutes)
        writeUnknownFields(unknown, to: defaults)
    }
}

/// Runs `write` under `seal` — unconditionally for an unscoped caller (a test,
/// a preview) — and returns whether it ran.
func commitSharedStateWrite(under seal: (any SharedStateWriteSeal)?, _ write: () -> Void) -> Bool {
    guard let seal else {
        write()
        return true
    }
    return seal.commitWrite(write)
}
