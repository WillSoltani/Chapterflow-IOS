import CryptoKit
import Foundation
import SwiftUI
import WidgetKit

// MARK: - Shared state keys
// Must stay in sync with SharedStateKeys in Persistence/SharedAppStateSnapshot.swift.
// The owner stamp, the unknown-field marker and the published identity are
// spelled once on this side, in SharedExtensionKit/WidgetSnapshotOwnership.swift
// (the owner rule this target compiles); `AppGroupSurfaceGuardTests` pins both
// files against Persistence.

private enum Keys {
    static let streakDays          = "shared.streakDays"
    static let longestStreak       = "shared.longestStreak"
    static let streakShieldsHeld   = "shared.streakShieldsHeld"
    static let streakAtRisk        = "shared.streakAtRisk"
    static let dueReviewCount      = "shared.dueReviewCount"
    static let dailyGoalMinutes    = "shared.dailyGoalMinutes"
    static let goalProgressMinutes = "shared.goalProgressMinutes"
    static let continueBookId          = "shared.continueBookId"
    static let continueBookTitle       = "shared.continueBookTitle"
    static let continueBookCoverEmoji  = "shared.continueBookCoverEmoji"
    static let continueBookCoverColor  = "shared.continueBookCoverColor"
    static let continueBookArtworkFingerprint = "shared.continueBookArtworkFingerprint"
    static let continueChapterNumber   = "shared.continueChapterNumber"
    static let continueProgress        = "shared.continueProgress"
    static let lastUpdated             = "shared.lastUpdated"
    static let continueIdentityStamp   = "shared.continueIdentityStamp"
    static let ownerStamp              = WidgetSnapshotOwnership.ownerStampKey
    static let unknownFields           = WidgetSnapshotOwnership.unknownFieldsKey
}

private let appGroupID = "group.com.chapterflow"
private let goalTiers = [10, 20, 30]
private let defaultGoalMinutes = 10

// MARK: - Staged cover artwork

/// Reads the one cover asset the app staged into the App Group.
///
/// Mirrors `WidgetArtworkStore` in the Persistence module — the widget target
/// links no local packages, so the layout is spelled out twice and
/// `WidgetArtworkPolicyTests` fails when the two spellings drift.
///
/// A widget timeline NEVER fetches (D2-WIDGET-ARTWORK). Everything here is a
/// file read of bytes the app already had cached, and every failure — nothing
/// staged, a different book's cover, an unreadable or oversized file — returns
/// `nil`, which the widget draws as the generated cover rather than as a
/// spinner or a stale image.
///
/// ### What fills the slot — WP-COVER-03
/// The app stages one cover here on every App Group publish: `SharedStateWriter`
/// asks `LibraryFeature`'s `WidgetCoverProducer` for the cover the app has
/// ALREADY cached for the continue-reading book, and stages what comes back.
/// A book with no cached cover stages nothing and publishes no fingerprint, so
/// ``data(bookId:fingerprint:containerRoot:)`` answers `nil` and the widget
/// draws its generated cover — still the honest placeholder, now the exception
/// rather than the rule.
enum WidgetStagedArtwork {
    static let directoryName = "WidgetArtwork"
    static let fileName = "continue-cover"
    static let identitySeparator: Character = "\u{1F}"
    static let headerTerminator: Character = "\u{1E}"

    /// Must equal `WidgetArtworkStore.byteCapacity`: the Continue Reading
    /// cover, at the densest scale, four bytes a pixel.
    static let byteCapacity: Int = {
        let width: Double = (56.0 * 3.0).rounded(.up)
        let height: Double = (56.0 * 1.3 * 3.0).rounded(.up)
        return Int(width * height * 4.0)
    }()

    /// The staged cover of `bookId`/`fingerprint`, or `nil`.
    ///
    /// The identity is stored INSIDE the file, so a cover staged for one book
    /// cannot be handed back for another however the slot came to hold it.
    static func data(bookId: String?, fingerprint: String?, containerRoot: URL?) -> Data? {
        guard let bookId, !bookId.isEmpty,
              let fingerprint, !fingerprint.isEmpty,
              let file = containerRoot?
                  .appending(path: directoryName, directoryHint: .isDirectory)
                  .appending(path: fileName),
              let raw = try? Data(contentsOf: file),
              let terminator = raw.firstIndex(of: headerTerminator.asciiValue ?? 0x1E),
              let header = String(data: raw[raw.startIndex..<terminator], encoding: .utf8)
        else { return nil }

        let parts = header.split(separator: identitySeparator, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == bookId, parts[1] == fingerprint else { return nil }

        let payload = Data(raw[raw.index(after: terminator)...])
        guard !payload.isEmpty, payload.count <= byteCapacity else { return nil }
        return payload
    }

    /// The real App Group container, or `nil` when this process cannot reach it.
    static var containerRoot: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// The continue-reading card, as ONE value.
    ///
    /// Grouped rather than passed field by field so the digest below cannot be
    /// computed from two of them transposed — seven positional arguments is
    /// exactly the shape a caller gets wrong once and never notices, because a
    /// transposed canonical string still hashes and the widget just goes quiet.
    /// Mirrors the seven fields `SharedAppStateSnapshot` stamps.
    struct Card {
        var bookId: String
        var title: String?
        var emoji: String?
        var color: String?
        var fingerprint: String?
        var chapter: Int?
        var progress: Double?

        /// The digest the app committed this card with.
        ///
        /// Mirrors `SharedAppStateSnapshot.continueIdentityStamp`: the same
        /// seven fields, in the same order, joined by the same separator. The
        /// order is part of the contract — swapping two fields would still
        /// hash, and would silently reject every card the app writes.
        var identityStamp: String {
            let canonical = [
                bookId,
                title ?? "",
                emoji ?? "",
                color ?? "",
                fingerprint ?? "",
                chapter.map(String.init) ?? "",
                progress.map { String(format: "%.6f", $0) } ?? "",
            ].joined(separator: String(identitySeparator))
            return SHA256.hash(data: Data(canonical.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
        }
    }
}

// MARK: - WidgetSnapshot

/// Snapshot of widget-relevant user state read from the App Group.
///
/// Mirrors `SharedAppStateSnapshot` in the Persistence module.
/// Both structs must stay in sync (same keys, same field semantics).
struct WidgetSnapshot: Sendable {
    var streakDays: Int
    var longestStreak: Int
    var streakShieldsHeld: Int
    var streakAtRisk: Bool
    var continueBookId: String?
    var continueBookTitle: String?
    var continueBookCoverEmoji: String?
    var continueBookCoverColor: String?
    var continueChapterNumber: Int?
    var continueProgress: Double?
    /// The staged cover asset for ``continueBookId``, already proved to belong
    /// to it. `nil` means the widget draws the generated cover — the honest
    /// placeholder, because a widget timeline never fetches (D2-WIDGET-ARTWORK).
    ///
    /// `nil` whenever the app had no cached cover to stage for this book
    /// (WP-COVER-03 — see ``WidgetStagedArtwork``).
    var continueArtwork: Data? = nil
    /// The due-card total the server confirmed; `nil` when the publish could
    /// not vouch for it. Unknown is not zero: no view draws a number for `nil`.
    var dueReviewCount: Int?
    var dailyGoalMinutes: Int
    /// Today's measured minutes; `nil` when they are unknown — never `0`.
    var goalProgressMinutes: Int?
    var lastUpdated: Date
    var isAccountDataAvailable: Bool = true
    /// `false` when the publish marked the continue-reading card unknown.
    /// Unknown is not "no book": the widget shows its unavailable state, not
    /// the empty one that tells the reader they have nothing in progress.
    var isContinueReadingKnown: Bool = true

    var hasContinueReading: Bool { continueBookId != nil }

    /// The goal values a widget may state at `date`, or `nil` when it may state
    /// none: unknown minutes, or minutes published on another device day (V4-05).
    func confirmedGoal(at date: Date, in zone: TimeZone = .current) -> ConfirmedGoalProgress? {
        guard isAccountDataAvailable, let goalProgressMinutes,
              WidgetSnapshotOwnership.goalMinutesAreCurrent(lastUpdated: lastUpdated, at: date, in: zone) else { return nil }
        return ConfirmedGoalProgress(
            dailyGoalMinutes: dailyGoalMinutes,
            goalProgressMinutes: goalProgressMinutes
        )
    }

    /// The due count a widget may state, or `nil` when it may state none.
    var confirmedReviews: ConfirmedReviewCount? {
        guard isAccountDataAvailable, let dueReviewCount else { return nil }
        return ConfirmedReviewCount(dueReviewCount: dueReviewCount)
    }

    // MARK: - Factory

    /// What every timeline provider draws: the App Group snapshot, read
    /// through the owner rule (WP-ID-01B) and the card rules below.
    static func load() -> WidgetSnapshot {
        readStagedCard()
    }

    /// The card the App Group actually holds, read under the rules that make it
    /// safe to draw.
    ///
    /// Rule 0 comes first (WP-ID-01B): the snapshot is drawn only when its
    /// owner stamp names the account published as signed in on this device
    /// (``WidgetSnapshotOwnership``). A legacy snapshot with no stamp, another
    /// account's stamp, nobody signed in, a malformed value or an unreadable
    /// suite is ``ownerlessQuarantined`` — the only fallback. The owner is
    /// checked again after the fields are read, so a flush for a different
    /// account that starts mid-read (it removes the stamp first) quarantines
    /// the read instead of mixing two accounts.
    ///
    /// Then two card rules, both refusals — see the bodies below.
    static func readStagedCard(
        defaults: UserDefaults? = UserDefaults(suiteName: appGroupID),
        containerRoot: URL? = WidgetStagedArtwork.containerRoot
    ) -> WidgetSnapshot {
        guard let defaults,
              case .owned(let owner) = WidgetSnapshotOwnership.verdict(in: defaults)
        else { return .ownerlessQuarantined }
        let bookId = defaults.string(forKey: Keys.continueBookId)
        let title = defaults.string(forKey: Keys.continueBookTitle)
        let emoji = defaults.string(forKey: Keys.continueBookCoverEmoji)
        let color = defaults.string(forKey: Keys.continueBookCoverColor)
        let fingerprint = defaults.string(forKey: Keys.continueBookArtworkFingerprint)
        let chapter = defaults.object(forKey: Keys.continueChapterNumber) as? Int
        let progress = defaults.object(forKey: Keys.continueProgress) as? Double

        // Rule 1. A card is drawn only when the digest the app committed still
        // agrees with the fields around it. A stamp that disagrees is a write
        // this process arrived in the middle of, or one a suspended app never
        // finished; either way the fields do not belong to one another. No
        // stamp at all is a card no writer ever committed. Both answer the
        // same: there is no card, and the widget shows its empty state rather
        // than a title over the previous book's cover.
        let expected = bookId.map {
            WidgetStagedArtwork.Card(
                bookId: $0,
                title: title,
                emoji: emoji,
                color: color,
                fingerprint: fingerprint,
                chapter: chapter,
                progress: progress
            ).identityStamp
        }
        let committed = expected != nil
            && defaults.string(forKey: Keys.continueIdentityStamp) == expected

        // Rule 2. Imagery only for a committed card, and only when the staged
        // file names THIS book and THIS asset. Anything else is the generated
        // cover — the honest placeholder, since a timeline cannot go and fetch
        // a better one (D2-WIDGET-ARTWORK).
        let artwork = committed
            ? WidgetStagedArtwork.data(
                bookId: bookId,
                fingerprint: fingerprint,
                containerRoot: containerRoot
              )
            : nil

        let snapshot = WidgetSnapshot(
            streakDays: max(0, defaults.integer(forKey: Keys.streakDays)),
            longestStreak: max(0, defaults.integer(forKey: Keys.longestStreak)),
            streakShieldsHeld: max(0, defaults.integer(forKey: Keys.streakShieldsHeld)),
            streakAtRisk: defaults.bool(forKey: Keys.streakAtRisk),
            continueBookId: committed ? bookId : nil,
            continueBookTitle: committed ? title : nil,
            continueBookCoverEmoji: committed ? emoji : nil,
            continueBookCoverColor: committed ? color : nil,
            continueChapterNumber: committed ? chapter : nil,
            continueProgress: committed ? progress.map { max(0, min(1, $0)) } : nil,
            continueArtwork: artwork,
            dueReviewCount: WidgetSnapshotOwnership.confirmedCount(
                forKey: Keys.dueReviewCount, field: .dueReviewCount, in: defaults
            ),
            dailyGoalMinutes: (defaults.object(forKey: Keys.dailyGoalMinutes) as? Int)
                .map { goalTiers.contains($0) ? $0 : defaultGoalMinutes } ?? defaultGoalMinutes,
            goalProgressMinutes: WidgetSnapshotOwnership.confirmedCount(
                forKey: Keys.goalProgressMinutes, field: .goalProgressMinutes, in: defaults
            ),
            lastUpdated: (defaults.object(forKey: Keys.lastUpdated) as? Double)
                .map { Date(timeIntervalSince1970: $0) } ?? .distantPast,
            isContinueReadingKnown: !WidgetSnapshotOwnership.unknownFields(in: defaults)
                .contains(.continueReading)
        )
        // Rule 0 again, after the reads: the same owner, still signed in.
        guard WidgetSnapshotOwnership.verdict(in: defaults) == .owned(account: owner) else {
            return .ownerlessQuarantined
        }
        return snapshot
    }

    static let ownerlessQuarantined = WidgetSnapshot(
        streakDays: 0,
        longestStreak: 0,
        streakShieldsHeld: 0,
        streakAtRisk: false,
        continueBookId: nil,
        continueBookTitle: nil,
        continueBookCoverEmoji: nil,
        continueBookCoverColor: nil,
        continueChapterNumber: nil,
        continueProgress: nil,
        dueReviewCount: nil,
        dailyGoalMinutes: defaultGoalMinutes,
        goalProgressMinutes: nil,
        lastUpdated: .distantPast,
        isAccountDataAvailable: false
    )

    static let placeholder = WidgetSnapshot(
        streakDays: 12,
        longestStreak: 30,
        streakShieldsHeld: 1,
        streakAtRisk: false,
        continueBookId: "placeholder",
        continueBookTitle: "Atomic Habits",
        continueBookCoverEmoji: "⚛️",
        continueBookCoverColor: "#3A86FF",
        continueChapterNumber: 5,
        continueProgress: 0.62,
        dueReviewCount: 7,
        dailyGoalMinutes: 20,
        goalProgressMinutes: 14,
        lastUpdated: Date()
    )
}

/// The goal values a widget may state: an owned snapshot whose minutes for
/// today were measured. The goal-ring views take this, so they cannot be
/// handed an unknown progress to draw as an empty ring.
struct ConfirmedGoalProgress: Sendable {
    let dailyGoalMinutes: Int
    let goalProgressMinutes: Int

    var goalFraction: Double {
        guard dailyGoalMinutes > 0 else { return 0 }
        return min(1.0, Double(goalProgressMinutes) / Double(dailyGoalMinutes))
    }

    var isDailyGoalMet: Bool { goalFraction >= 1.0 }
}

/// The due count a widget may state: an owned snapshot whose total the server
/// confirmed. The review views take this, so they cannot draw "0 due" for an
/// unknown count.
struct ConfirmedReviewCount: Sendable {
    let dueReviewCount: Int
}

/// Fail-closed presentation for a snapshot this widget may not draw: not the
/// signed-in account's own (WP-ID-01B), or — for the widget whose subject it
/// is — a value the publish could not vouch for. It never turns quarantine
/// defaults into claims about the current account.
struct WidgetAccountDataUnavailableView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "person.crop.circle.badge.questionmark")
                }
            case .accessoryInline:
                Label("Open ChapterFlow", systemImage: "book.closed")
            case .accessoryRectangular:
                Label("Account data unavailable", systemImage: "book.closed")
                    .font(.footnote.weight(.semibold))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            default:
                VStack(spacing: .wS8) {
                    Image(systemName: "book.closed.fill")
                        .font(.title2)
                        .foregroundStyle(Color.cfWidgetAccent)
                    Text("Open ChapterFlow")
                        .font(.headline)
                    Text("Account data is unavailable here.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.wS16)
            }
        }
        .containerBackground(.background, for: .widget)
        .widgetURL(URL(string: "chapterflow://library"))
    }
}

// MARK: - Colour from a published hex string
// The design tokens (accent, flame, radii, spacing, type) live in
// WidgetDesignTokens.swift, the target's one token-definition site.

extension Color {
    /// Initialises a `Color` from a hex string like "#3A86FF" or "3A86FF".
    /// Returns `nil` when the string is not a valid 6-digit hex.
    init?(hexString: String?) {
        guard let raw = hexString?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#")),
              raw.count == 6,
              let value = UInt64(raw, radix: 16)
        else { return nil }
        self.init(
            red:   Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8)  & 0xFF) / 255,
            blue:  Double(value         & 0xFF) / 255
        )
    }
}
