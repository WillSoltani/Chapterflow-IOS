import Foundation
import Models

/// A shareable gift code that grants a recipient Pro access for one week.
///
/// Returned by `GET /book/me/gifts/{code}` (preview before claiming) and
/// `POST /book/me/gifts` (newly created gift) and referenced after
/// `POST /book/me/gifts/{code}/claim`.
public struct Gift: Codable, Sendable, Equatable {
    public let code: String
    /// The product granted (e.g. `"pro_week"`).
    public let giftType: String
    /// Display name of the user who created this gift, if provided by the server.
    ///
    /// Attacker-controlled free text from a stranger the recipient need not know.
    /// It is NEVER rendered on its own: ``GiftSenderAttribution`` decides whether
    /// it may reach the screen, and it may only when ``senderUserId`` says who it
    /// belongs to and the acting account has not blocked them.
    public let senderDisplayName: String?
    /// The sender's user id — the identity a block is keyed on.
    ///
    /// `nil` on the deployed contract: `GET /book/me/gifts/{code}` returns
    /// "only the giver's chosen display name (never their email or id)", so this
    /// device cannot tell whether the sender is somebody it has blocked. See the
    /// WP-SAFE-03 addendum in
    /// `docs/API-CONTRACT-MISMATCH-AND-RECONCILIATION-PLAN.md`, where the field
    /// is routed to a backend package — together with the response-shape gap
    /// that makes this whole initialiser unreachable in production today: the
    /// deployed preview body is flat, carries no `code`, and is not the
    /// `GiftPreviewResponse` envelope `LiveSocialRepository` asks for, so it
    /// throws before any sender field is read.
    ///
    /// Decoded from every plausible spelling the deployed house style might ship
    /// it under, for the same reason ``BlockedUser`` accepts several: the API
    /// hand-projects each route and keys identities inconsistently, and a
    /// strict-single-key decode would silently drop the field and leave every
    /// sender permanently unblockable. Absent it stays `nil`, which is the safe
    /// answer — a sender this device cannot check is one it will not name.
    public let senderUserId: String?
    public let status: GiftStatus
    /// ISO-8601 creation timestamp.
    public let createdAt: String?
    /// ISO-8601 expiry timestamp; nil means no expiry.
    public let expiresAt: String?

    public init(
        code: String,
        giftType: String,
        senderDisplayName: String?,
        senderUserId: String? = nil,
        status: GiftStatus,
        createdAt: String?,
        expiresAt: String?
    ) {
        self.code = code
        self.giftType = giftType
        self.senderDisplayName = senderDisplayName
        self.senderUserId = senderUserId
        self.status = status
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    // MARK: - Wire decoding

    /// Every spelling of a gift's fields this client accepts, canonical first.
    ///
    /// Only the SENDER keys are tolerant. The rest are pinned to the names the
    /// model has always used: widening a field nothing has asked for adds decode
    /// paths no test drives, and the sender pair is the one this device's safety
    /// decisions actually turn on.
    private enum WireKeys: String, CodingKey {
        case code
        case giftType
        // `senderName` is the DEPLOYED spelling
        // (`app/app/api/book/me/gifts/[code]/route.ts`); `senderDisplayName` is
        // the canonical one this model encodes.
        case senderDisplayName, senderName
        // `senderUserId` is the field routed to the backend; `giverUserId` is
        // what the deployed route calls the same person internally, and
        // `senderId` is the house style's short form.
        case senderUserId, giverUserId, senderId
        case status
        case createdAt
        case expiresAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKeys.self)
        code = try container.decode(String.self, forKey: .code)
        giftType = try container.decode(String.self, forKey: .giftType)
        senderDisplayName = container.decodeFirst(
            String.self, keys: [.senderDisplayName, .senderName]
        )
        senderUserId = container.decodeFirst(
            String.self, keys: [.senderUserId, .giverUserId, .senderId]
        )
        status = try container.decode(GiftStatus.self, forKey: .status)
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt)
    }

    /// Always writes the canonical spellings, so a gift cached by this client
    /// decodes through the same path a server payload does.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKeys.self)
        try container.encode(code, forKey: .code)
        try container.encode(giftType, forKey: .giftType)
        try container.encodeIfPresent(senderDisplayName, forKey: .senderDisplayName)
        try container.encodeIfPresent(senderUserId, forKey: .senderUserId)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(expiresAt, forKey: .expiresAt)
    }

    /// A short human-readable description of what this gift grants.
    public var giftTypeLabel: String {
        switch giftType.lowercased() {
        case "pro_week":  return "1 Week of Pro"
        case "pro_month": return "1 Month of Pro"
        default:          return giftType
        }
    }
}

/// The lifecycle state of a gift code.
///
/// Tolerant: unrecognised server values map to `.unknown(rawValue)` — never crashes a view.
public enum GiftStatus: Sendable, Equatable {
    case pending
    case claimed
    case expired
    /// An unrecognised server value. Views must handle this with a sensible fallback.
    case unknown(String)
}

extension GiftStatus: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw.lowercased() {
        case "pending": self = .pending
        case "claimed": self = .claimed
        case "expired": self = .expired
        default:        self = .unknown(raw)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .pending:         try container.encode("pending")
        case .claimed:         try container.encode("claimed")
        case .expired:         try container.encode("expired")
        case .unknown(let r):  try container.encode(r)
        }
    }
}

// MARK: - Response envelopes

/// Response envelope for `GET /book/me/gifts/{code}`.
public struct GiftPreviewResponse: Codable, Sendable {
    public let gift: Gift
}

/// Response envelope for `POST /book/me/gifts` (create).
public struct CreateGiftResponse: Codable, Sendable {
    public let gift: Gift
}

/// Response envelope for `POST /book/me/gifts/{code}/claim`.
///
/// Always re-fetch `/book/me/entitlements` after a successful claim —
/// never grant Pro client-side.
public struct GiftClaimResponse: Codable, Sendable {
    public let gift: Gift
    /// Optional human-readable confirmation from the server.
    public let message: String?
}

// MARK: - Domain result

/// The result of a successful gift claim, combining the claimed gift and
/// any server confirmation message.
public struct GiftClaimResult: Sendable, Equatable {
    public let gift: Gift
    public let message: String?

    public init(gift: Gift, message: String?) {
        self.gift = gift
        self.message = message
    }
}
