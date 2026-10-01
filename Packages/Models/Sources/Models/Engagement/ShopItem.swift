/// A cosmetic the Insight Points shop sells.
///
/// ## Deployed shape (authority: backend `ef6f6a7ee`)
/// `GET /book/me/shop` (`me/shop/route.ts:70-93`) maps the personalization
/// catalog to `{id, name, description, type, ipCost, tierGate, meetsTierGate,
/// affordable}`. `type` is `theme|frame|seasonal`
/// (`app/book/_lib/personalization-catalog.ts:6`); a future type decodes to
/// ``ShopItemKind/unknown(_:)`` rather than dropping the item. The server
/// sends no ownership and no equipped state, and has no equip route, so this
/// model carries neither.
public struct ShopItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    /// The wire `type`.
    public let kind: ShopItemKind
    public let name: String
    public let description: String
    /// Price in Insight Points (`ipCost`).
    public let ipCost: Int
    /// The tier the server requires before this item can be bought, if any.
    public let tierGate: TierKey?
    /// Whether the server says the user's tier meets ``tierGate``; `nil` = unknown.
    public let meetsTierGate: Bool?
    /// Whether the server says the user can afford it; `nil` = unknown.
    public let affordable: Bool?

    public init(
        id: String,
        kind: ShopItemKind,
        name: String,
        description: String,
        ipCost: Int,
        tierGate: TierKey? = nil,
        meetsTierGate: Bool? = nil,
        affordable: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.description = description
        self.ipCost = ipCost
        self.tierGate = tierGate
        self.meetsTierGate = meetsTierGate
        self.affordable = affordable
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, description, type, ipCost, tierGate, meetsTierGate, affordable
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(ShopItemKind.self, forKey: .type)
        name = try c.decode(String.self, forKey: .name)
        description = c.decodeFirst(String.self, keys: [.description]) ?? ""
        ipCost = try c.decode(Int.self, forKey: .ipCost)
        tierGate = c.decodeFirst(TierKey.self, keys: [.tierGate])
        meetsTierGate = c.decodeFirst(Bool.self, keys: [.meetsTierGate])
        affordable = c.decodeFirst(Bool.self, keys: [.affordable])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        try c.encode(ipCost, forKey: .ipCost)
        try c.encodeIfPresent(tierGate, forKey: .tierGate)
        try c.encodeIfPresent(meetsTierGate, forKey: .meetsTierGate)
        try c.encodeIfPresent(affordable, forKey: .affordable)
    }
}

// MARK: - ShopItemKind

/// The wire `type` of a shop item.
///
/// Every switch over this enum must handle `.unknown` explicitly rather than
/// using `@unknown default`.
public enum ShopItemKind: Codable, Sendable, Equatable {
    case theme
    case frame
    case seasonal
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "theme":    self = .theme
        case "frame":    self = .frame
        case "seasonal": self = .seasonal
        default:         self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var rawValue: String {
        switch self {
        case .theme:          return "theme"
        case .frame:          return "frame"
        case .seasonal:       return "seasonal"
        case .unknown(let r): return r
        }
    }

    /// SF Symbol for this item kind.
    public var systemImage: String {
        switch self {
        case .theme:    return "paintpalette.fill"
        case .frame:    return "rectangle.inset.filled"
        case .seasonal: return "sparkles"
        case .unknown:  return "questionmark.circle.fill"
        }
    }

    /// Known cases for display; excludes `.unknown`.
    public static let allCases: [ShopItemKind] = [.theme, .frame, .seasonal]
}

// MARK: - ShopPurchaseResponse

/// Response from `POST /book/me/shop` for a cosmetic (`me/shop/route.ts:216-220`):
/// `{itemId, balance, message}`. `balance` is the server's balance after the
/// purchase.
public struct ShopPurchaseResponse: Codable, Sendable, Equatable {
    public let itemId: String
    public let balance: Int
    public let message: String?

    public init(itemId: String, balance: Int, message: String?) {
        self.itemId = itemId
        self.balance = balance
        self.message = message
    }
}
