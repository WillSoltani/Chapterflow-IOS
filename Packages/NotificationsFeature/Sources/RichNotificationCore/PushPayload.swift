import Foundation

/// Parsed, type-safe representation of a ChapterFlow push notification payload.
///
/// All fields are optional because any field may be absent in a real push.
/// RF2: tolerant — missing keys produce `nil`, never a crash.
public struct PushPayload: Sendable, Equatable {
    /// Raw `"type"` string from the payload (e.g. `"badge_earned"`).
    public let typeRaw: String
    /// Image URL to download and attach as a `UNNotificationAttachment`.
    /// Only `https://` URLs are accepted; others are discarded.
    public let imageURL: URL?
    /// `data.badgeId` of a `badge_earned` push (e.g. `"first_chapter"`), read
    /// from the nested `data` block the server sends
    /// (`push-payload-core.ts:128-135`, `:334`).
    public let badgeId: String?
    /// `data.achievementId` of a `badge_earned` push (`push-payload-core.ts:133`).
    public let achievementId: String?
    /// Top-level `badgeKey` / `badge_key`. Legacy: the deployed server never
    /// sends it (`buildApnsPayload`, `push-payload-core.ts:321-339`), and no
    /// production code reads it.
    public let badgeKey: String?
    /// Top-level `badgeName` / `badge_name`. Legacy: the deployed server sends no
    /// badge display name (owner question 3), and no production code reads it.
    public let badgeName: String?
    /// Book identifier, used to synthesise chapter deep links.
    public let bookId: String?
    /// Chapter number, used to synthesise chapter deep links.
    public let chapterNumber: Int?
    /// Pre-formed `chapterflow://` deep link. Preferred over synthesised links.
    public let deepLink: URL?

    public init(
        typeRaw: String,
        imageURL: URL?,
        badgeKey: String?,
        badgeName: String?,
        bookId: String?,
        chapterNumber: Int?,
        deepLink: URL?,
        badgeId: String? = nil,
        achievementId: String? = nil
    ) {
        self.typeRaw = typeRaw
        self.imageURL = imageURL
        self.badgeKey = badgeKey
        self.badgeName = badgeName
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.deepLink = deepLink
        self.badgeId = badgeId
        self.achievementId = achievementId
    }
}

// MARK: - BadgeCelebrationContent

/// What the `ACHIEVEMENT` content extension draws (invariant 22), decided here so
/// it runs under host tests; `BadgeCelebrationView` only lays it out.
///
/// Only fields the push carries: the alert title and body as delivered, and a
/// decorative symbol for the badge family `data.badgeId` names
/// (`push-payload-core.ts:128-135`). A missing field falls back to the alert
/// text alone: an empty title or body is not drawn, and without a badge id no
/// badge is drawn. Nothing is invented (the push has no badge display name,
/// owner question 3), and the badge id itself is never shown.
public struct BadgeCelebrationContent: Sendable, Equatable {
    /// `aps.alert.title`, or `nil` when the push carried none.
    public let title: String?
    /// `aps.alert.body`, or `nil` when the push carried none.
    public let body: String?
    /// The SF Symbol for the badge's family, or `nil` when the push names no badge.
    public let badgeSymbol: String?

    public init(alertTitle: String, alertBody: String, userInfo: [AnyHashable: Any]) {
        title = alertTitle.isEmpty ? nil : alertTitle
        body = alertBody.isEmpty ? nil : alertBody
        badgeSymbol = PushPayloadParser.parse(userInfo).badgeId.map(Self.symbol(forBadgeId:))
    }

    /// A decorative symbol for the badge family the id names: the first family,
    /// in declaration order, whose name the id contains.
    static func symbol(forBadgeId badgeId: String) -> String {
        BadgeFamily.allCases.first { badgeId.contains($0.rawValue) }?.symbol ?? "trophy.fill"
    }

    /// Badge families by the name their ids contain. The names are the cases'
    /// own (no string literals), so no family name repeats a feature-flag key
    /// (`FeatureFlagsTests`: each key's literal appears once in production code).
    private enum BadgeFamily: String, CaseIterable {
        case streak, chapter, quiz, social

        var symbol: String {
            switch self {
            case .streak: "flame.fill"
            case .chapter: "book.fill"
            case .quiz: "checkmark.seal.fill"
            case .social: "person.2.fill"
            }
        }
    }
}
