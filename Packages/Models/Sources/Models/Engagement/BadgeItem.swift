/// An achievement badge the user has earned.
///
/// ## Deployed shape (authority: backend `ef6f6a7ee`)
/// `GET /book/me/badges` (`me/badges/route.ts:29-36`, rows from
/// `_lib/book-metrics-repo.ts:161-187`) returns ONLY earned award records,
/// `{awards: [{userId, badgeId, earnedAt, updatedAt, tier?}]}`: no name, no
/// description, no category, and no progress or target. Only `badgeId` is
/// required. A name the body does not carry is ``genericName``, never the raw
/// `badgeId`; the EngagementFeature catalog (generated from the backend's
/// badge definitions) names known ids. No badge carries progress or a target,
/// because the server sends none.
public struct BadgeItem: Codable, Sendable, Identifiable {
    public let badgeId: String
    public let name: String
    public let description: String
    public let category: String
    public let isEarned: Bool
    public let earnedAt: String?
    public let icon: String?

    public var id: String { badgeId }

    /// The label a badge gets when nothing names it. Never the raw id.
    public static let genericName = "Achievement"

    public init(
        badgeId: String,
        name: String,
        description: String,
        category: String,
        isEarned: Bool,
        earnedAt: String?,
        icon: String?
    ) {
        self.badgeId = badgeId
        self.name = name
        self.description = description
        self.category = category
        self.isEarned = isEarned
        self.earnedAt = earnedAt
        self.icon = icon
    }

    private enum WireKeys: String, CodingKey {
        case badgeId, name, description, category
        case isEarned, earnedAt, icon
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        badgeId = try c.decodeRequiredFirst(String.self, keys: [.badgeId])
        let sentName = c.decodeFirst(String.self, keys: [.name])
        name = sentName.flatMap { $0.isEmpty ? nil : $0 } ?? Self.genericName
        description = c.decodeFirst(String.self, keys: [.description]) ?? ""
        category = c.decodeFirst(String.self, keys: [.category]) ?? "achievement"
        earnedAt = c.decodeFirst(String.self, keys: [.earnedAt])
        // An award record IS an earned badge; `earnedAt` may be "" when the
        // stored row lacked it (`book-metrics-repo.ts:180`).
        isEarned = c.decodeFirst(Bool.self, keys: [.isEarned]) ?? (earnedAt != nil)
        icon = c.decodeFirst(String.self, keys: [.icon])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKeys.self)
        try c.encode(badgeId, forKey: .badgeId)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        try c.encode(category, forKey: .category)
        try c.encode(isEarned, forKey: .isEarned)
        try c.encodeIfPresent(earnedAt, forKey: .earnedAt)
        try c.encodeIfPresent(icon, forKey: .icon)
    }
}

/// Response from `GET /book/me/badges`.
/// Decodes the array lossily — one malformed badge is dropped and logged
/// while the rest of the collection survives.
///
/// ## Wire-shape tolerance (contract reconciliation)
/// The deployed route keys the list `awards`; the canonical cache shape is
/// `badges`. Both decode; encoding stays canonical. A body with NEITHER key is
/// a decode failure: the server did not say which badges were earned, and an
/// empty list would claim it said "none".
public struct BadgesResponse: Codable, Sendable {
    public let badges: [BadgeItem]

    private enum CodingKeys: String, CodingKey { case badges, awards }

    public init(badges: [BadgeItem]) {
        self.badges = badges
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.badges) {
            self.badges = try container.decodeLossy(BadgeItem.self, forKey: .badges)
        } else {
            self.badges = try container.decodeLossy(BadgeItem.self, forKey: .awards)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(badges, forKey: .badges)
    }
}
