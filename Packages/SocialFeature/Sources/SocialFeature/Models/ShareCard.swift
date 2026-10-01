import Models

// MARK: - Card type

/// The kind of achievement being shared. Server-evolution contract: unknown raw
/// values decode to `.unknown(rawValue)` — never crash a share flow.
public enum ShareCardType: Sendable, Equatable {
    case chapter
    case badge
    case streak
    case book
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .chapter:          return "chapter"
        case .badge:            return "badge"
        case .streak:           return "streak"
        case .book:             return "book"
        case .unknown(let s):   return s
        }
    }

    public init(rawValue: String) {
        switch rawValue.lowercased() {
        case "chapter":  self = .chapter
        case "badge":    self = .badge
        case "streak":   self = .streak
        case "book":     self = .book
        default:         self = .unknown(rawValue)
        }
    }
}

extension ShareCardType: RawRepresentable {}

extension ShareCardType: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = ShareCardType(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Share destination

/// Where the reader shared a card, as `POST /book/me/share-events` names it.
///
/// Closed on purpose: the deployed route accepts exactly these four
/// (`me/share-events/route.ts:19`, `VALID_DESTINATIONS`) and answers anything
/// else with 400 `invalid_destination` (`:39-41`), so the client has no way to
/// spell a destination the server refuses.
public enum ShareEventDestination: String, Sendable, Equatable, CaseIterable, Codable {
    case clipboard
    case twitter
    case linkedin
    case download

    /// `UIActivity.ActivityType` raw values the share sheet reports, and the
    /// destination each one is. Raw strings rather than UIKit's constants so the
    /// mapping (and its tests) compile on the macOS host. The UIKit spellings:
    /// `.copyToPasteboard`, `.postToTwitter`, `.saveToCameraRoll`; the last is
    /// LinkedIn's share extension bundle identifier.
    static let activityTypes: [String: ShareEventDestination] = [
        "com.apple.UIKit.activity.CopyToPasteboard": .clipboard,
        "com.apple.UIKit.activity.PostToTwitter": .twitter,
        "com.apple.UIKit.activity.SaveToCameraRoll": .download,
        "com.linkedin.LinkedIn.ShareExtension": .linkedin,
    ]

    /// The destination for a share-sheet activity, or `nil` when the route has
    /// no destination for it (Messages, AirDrop, Mail, an unknown extension, or
    /// no activity at all). A `nil` posts nothing: there is no `other`.
    public init?(activityType: String?) {
        guard let activityType, let destination = Self.activityTypes[activityType] else { return nil }
        self = destination
    }
}

// MARK: - Request / response

/// POST body for `POST /book/me/share-events`.
public struct ShareEventBody: Encodable, Sendable, Equatable {
    public let cardType: String
    public let destination: String

    public init(cardType: ShareCardType, destination: ShareEventDestination) {
        self.cardType = cardType.rawValue
        self.destination = destination.rawValue
    }
}

/// Minimal acknowledgement returned by `POST /book/me/share-events`.
public struct ShareEventResponse: Codable, Sendable {
    public let success: Bool?

    public init(success: Bool?) {
        self.success = success
    }
}

// MARK: - Card render input

/// Typed input for rendering each share card variant.
///
/// Carries only the data the card view needs — no network types, no UI state,
/// and no referral code: referrals are cut (OD-11), so a card links nobody to one.
public enum ShareCardInput: Sendable, Equatable {
    /// A completed chapter.
    case chapter(
        bookTitle: String,
        bookEmoji: String,
        chapterNumber: Int,
        chapterTitle: String,
        userName: String?,
        tier: ProfileTier
    )

    /// An earned badge.
    case badge(
        badgeName: String,
        badgeDescription: String,
        badgeIcon: String?,
        category: String,
        userName: String?,
        tier: ProfileTier
    )

    /// A streak milestone.
    case streak(
        days: Int,
        userName: String?,
        tier: ProfileTier
    )

    /// A completed book.
    case book(
        bookTitle: String,
        bookEmoji: String,
        authorName: String?,
        totalChapters: Int,
        userName: String?,
        tier: ProfileTier
    )

    /// The `ShareCardType` corresponding to this input.
    public var cardType: ShareCardType {
        switch self {
        case .chapter: return .chapter
        case .badge:   return .badge
        case .streak:  return .streak
        case .book:    return .book
        }
    }
}
