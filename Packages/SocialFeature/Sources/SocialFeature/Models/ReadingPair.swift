import Foundation
import Models

// MARK: - PairStatus

/// Lifecycle state of a reading partnership.
///
/// Uses `.unknown(String)` for forward-compatibility per RF2 — an unrecognised
/// server value must never crash a view.
public enum PairStatus: Sendable, Equatable {
    case active
    case pending
    case expired
    case unknown(String)
}

extension PairStatus: Codable {
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw.lowercased() {
        case "active":   self = .active
        case "pending":  self = .pending
        // The deployed pair records use "ended" for a finished partnership —
        // semantically our `.expired` (contract reconciliation).
        case "expired", "ended": self = .expired
        default:         self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .active:           try container.encode("active")
        case .pending:          try container.encode("pending")
        case .expired:          try container.encode("expired")
        case .unknown(let raw): try container.encode(raw)
        }
    }

    /// Human-readable label for display in the UI.
    public var displayLabel: String {
        switch self {
        case .active:         return "Active"
        case .pending:        return "Pending"
        case .expired:        return "Expired"
        case .unknown:        return "Unknown"
        }
    }
}

// MARK: - ReadingPair

/// The reader's reading partnership, as `GET /book/me/pairs` reports it.
///
/// The deployed route (`me/pairs/route.ts:10-21`) returns ONE active pairing:
/// the stored pair item plus a PII-safe `partner` summary
/// (`_lib/pair-repo.ts:238-245`): `displayName`, `currentStreak`,
/// `booksInProgress` and `lastActiveDate`. Those are the only partner figures
/// the server has, so they are the only ones modelled. There is no partner tier
/// and no books-finished count on any route, and a figure the body does not
/// carry is `nil` (unknown), never 0 (CR1-thin-feature-correctness-10).
///
/// From W2-BE-WEB-LEGAL (V1-02, OD-33) the summary also carries the partner's
/// `visibility` toggles, and each figure follows its toggle: what a screen may
/// state is ``streakFigure``, ``booksInProgressFigure`` and ``lastActiveFigure``,
/// never the raw values (V1-05).
///
/// There is no per-partner `GET /book/me/pairs/{partnerId}` (that route exports
/// DELETE only); a pair's detail always comes from this list
/// (``SocialRepository/getPair(partnerId:)``).
public struct ReadingPair: Codable, Sendable, Identifiable, Equatable {
    /// The partner's user id (also this row's identity).
    public let partnerId: String
    public let partnerDisplayName: String?
    public let partnerAvatarUrl: String?
    public let partnerAvatarEmoji: String?
    /// `partner.currentStreak`; `nil` when the body carried no partner summary,
    /// the partner hid it, or the V1-02 server could not read it. The deployed
    /// server (`ef6f6a7ee`) sends 0 when it could not read the streak, so this
    /// is never presented as more than the number.
    public let partnerCurrentStreak: Int?
    /// `partner.booksInProgress`; `nil` when unknown.
    public let partnerBooksInProgress: Int?
    /// `partner.lastActiveDate`, a coarse `YYYY-MM-DD` day; `nil` when the
    /// partner has no recorded activity or the summary is absent.
    public let partnerLastActiveDate: String?
    public let status: PairStatus
    public let pairedAt: String?
    /// `partner.visibility`: the partner's own `settings.privacy.publicProfile`
    /// toggles. `nil` is unknown visibility (a body without the key, as the
    /// deployed server sends until W8, or a malformed one): a figure is then
    /// shown if the server sent it and unknown if not, never "hidden".
    public let partnerVisibility: PartnerVisibility?

    public var id: String { partnerId }

    public init(
        partnerId: String,
        partnerDisplayName: String?,
        partnerAvatarUrl: String?,
        partnerAvatarEmoji: String?,
        partnerCurrentStreak: Int?,
        partnerBooksInProgress: Int? = nil,
        partnerLastActiveDate: String? = nil,
        status: PairStatus,
        pairedAt: String?,
        partnerVisibility: PartnerVisibility? = nil
    ) {
        self.partnerId = partnerId
        self.partnerDisplayName = partnerDisplayName
        self.partnerAvatarUrl = partnerAvatarUrl
        self.partnerAvatarEmoji = partnerAvatarEmoji
        self.partnerCurrentStreak = partnerCurrentStreak
        self.partnerBooksInProgress = partnerBooksInProgress
        self.partnerLastActiveDate = partnerLastActiveDate
        self.status = status
        self.pairedAt = pairedAt
        self.partnerVisibility = partnerVisibility
    }

    /// Two-letter initials for the avatar fallback.
    public var initials: String {
        guard let name = partnerDisplayName, !name.isEmpty else { return "?" }
        let parts = name.split(separator: " ").prefix(2)
        return parts.compactMap { $0.first.map(String.init) }.joined().uppercased()
    }

    /// The same pairing with the partner summary's fields merged in.
    func merging(summary: PartnerSummary) -> ReadingPair {
        ReadingPair(
            partnerId: partnerId,
            partnerDisplayName: summary.displayName ?? partnerDisplayName,
            partnerAvatarUrl: partnerAvatarUrl,
            partnerAvatarEmoji: partnerAvatarEmoji,
            partnerCurrentStreak: summary.currentStreak ?? partnerCurrentStreak,
            partnerBooksInProgress: summary.booksInProgress ?? partnerBooksInProgress,
            partnerLastActiveDate: summary.lastActiveDate ?? partnerLastActiveDate,
            status: status,
            pairedAt: pairedAt,
            partnerVisibility: summary.visibility ?? partnerVisibility
        )
    }

    // MARK: - Wire-shape tolerance (contract reconciliation)
    // Only `partnerId` is required. The deployed pair item carries no partner
    // figures (they arrive in the separate `partner` summary, merged by
    // `PairsListResponse`), so each figure stays unknown until one arrives.

    private enum WireKeys: String, CodingKey {
        case partnerId, partnerDisplayName, partnerAvatarUrl, partnerAvatarEmoji
        case partnerCurrentStreak, partnerBooksInProgress, partnerLastActiveDate
        case status, pairedAt, partnerVisibility
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        partnerId = try c.decodeRequiredFirst(String.self, keys: [.partnerId])
        partnerDisplayName = c.decodeFirst(String.self, keys: [.partnerDisplayName])
        partnerAvatarUrl = c.decodeFirst(String.self, keys: [.partnerAvatarUrl])
        partnerAvatarEmoji = c.decodeFirst(String.self, keys: [.partnerAvatarEmoji])
        partnerCurrentStreak = c.decodeFirst(Int.self, keys: [.partnerCurrentStreak])
        partnerBooksInProgress = c.decodeFirst(Int.self, keys: [.partnerBooksInProgress])
        partnerLastActiveDate = c.decodeFirst(String.self, keys: [.partnerLastActiveDate])
        status = c.decodeFirst(PairStatus.self, keys: [.status]) ?? .unknown("")
        pairedAt = c.decodeFirst(String.self, keys: [.pairedAt])
        partnerVisibility = c.decodeFirst(VisibilityWire.self, keys: [.partnerVisibility])?.visibility
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKeys.self)
        try c.encode(partnerId, forKey: .partnerId)
        try c.encodeIfPresent(partnerDisplayName, forKey: .partnerDisplayName)
        try c.encodeIfPresent(partnerAvatarUrl, forKey: .partnerAvatarUrl)
        try c.encodeIfPresent(partnerAvatarEmoji, forKey: .partnerAvatarEmoji)
        try c.encodeIfPresent(partnerCurrentStreak, forKey: .partnerCurrentStreak)
        try c.encodeIfPresent(partnerBooksInProgress, forKey: .partnerBooksInProgress)
        try c.encodeIfPresent(partnerLastActiveDate, forKey: .partnerLastActiveDate)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(pairedAt, forKey: .pairedAt)
        try c.encodeIfPresent(partnerVisibility.map(VisibilityWire.init), forKey: .partnerVisibility)
    }
}

// MARK: - Partner figures (V1-05, OD-33)

/// What a pairs screen may state for one partner figure.
///
/// The shared V1-02/V1-05 contract (`w2/be-web-legal` @ 68efafe33,
/// `_lib/pair-partner-core.ts:1-40`): a hidden figure is `null` with its
/// visibility flag `false`; a figure whose read failed is `null` with its flag
/// `true`; never 0. A flag that is `false` hides the figure even if a value
/// came with it, so a toggle the partner turned off is never overridden.
public enum PartnerFigure<Value: Sendable & Equatable>: Sendable, Equatable {
    /// The server's value.
    case shown(Value)
    /// The partner turned the matching privacy toggle off.
    case hiddenByPartner
    /// Not known: the read failed, or the body predates `visibility`.
    case unknown

    init(_ value: Value?, visible flag: Bool?) {
        if flag == false {
            self = .hiddenByPartner
        } else if let value {
            self = .shown(value)
        } else {
            self = .unknown
        }
    }

    /// What the figure states once `format` renders a shown value: the hidden
    /// copy, or `nil` for unknown (drawn as the unknown placeholder).
    func statedText(_ format: (Value) -> String) -> String? {
        switch self {
        case .shown(let value): format(value)
        case .hiddenByPartner: PartnerFigureCopy.hidden
        case .unknown: nil
        }
    }
}

/// The copy for a partner figure that is not a value.
enum PartnerFigureCopy {
    /// A figure the partner chose not to share.
    static let hidden = String(localized: "Hidden by your partner")
    /// A figure that is not known.
    static let unknown = "—"
}

public extension ReadingPair {
    /// The partner's current streak, following `showStreak`.
    var streakFigure: PartnerFigure<Int> {
        PartnerFigure(partnerCurrentStreak, visible: partnerVisibility?.showStreak)
    }

    /// The partner's books in progress, following `showBooksFinished`.
    var booksInProgressFigure: PartnerFigure<Int> {
        PartnerFigure(partnerBooksInProgress, visible: partnerVisibility?.showBooksFinished)
    }

    /// The partner's last active day (`YYYY-MM-DD`). A streak signal, so it
    /// follows `showStreak`.
    var lastActiveFigure: PartnerFigure<String> {
        PartnerFigure(partnerLastActiveDate, visible: partnerVisibility?.showStreak)
    }
}

/// `partner.visibility` on the wire: both flags must be booleans, or the
/// object is unknown visibility (`nil`), never a guessed "hidden".
private struct VisibilityWire: Codable {
    let showStreak: Bool
    let showBooksFinished: Bool

    init(_ visibility: PartnerVisibility) {
        showStreak = visibility.showStreak
        showBooksFinished = visibility.showBooksFinished
    }

    var visibility: PartnerVisibility {
        PartnerVisibility(showStreak: showStreak, showBooksFinished: showBooksFinished)
    }
}

// MARK: - Partner summary

/// The deployed `partner` object of `GET /book/me/pairs`
/// (`_lib/pair-repo.ts:238-245`, built at `:314-363`), plus the V1-02
/// `visibility` toggles (`w2/be-web-legal` @ 68efafe33,
/// `_lib/pair-partner-core.ts` `PairPartnerSummary`). A field that is absent
/// or not of its type decodes as `nil`.
struct PartnerSummary: Decodable, Sendable {
    let displayName: String?
    let currentStreak: Int?
    let booksInProgress: Int?
    let lastActiveDate: String?
    let visibility: PartnerVisibility?

    private enum CodingKeys: String, CodingKey {
        case displayName, currentStreak, booksInProgress, lastActiveDate, visibility
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayName = c.decodeFirst(String.self, keys: [.displayName])
        currentStreak = c.decodeFirst(Int.self, keys: [.currentStreak])
        booksInProgress = c.decodeFirst(Int.self, keys: [.booksInProgress])
        lastActiveDate = c.decodeFirst(String.self, keys: [.lastActiveDate])
        visibility = c.decodeFirst(VisibilityWire.self, keys: [.visibility])?.visibility
    }
}

// MARK: - PairInvite

/// The invite returned by `POST /book/me/pairs/invite`.
///
/// Deployed body (`me/pairs/invite/route.ts:23-27`):
/// `{"inviteCode","inviteUrl","expiresAt"}`. The code is shown for manual
/// entry (iOS has no deferred deep linking) and `inviteUrl` is shared exactly
/// as the server sent it; the app never builds an invite URL itself.
public struct PairInvite: Codable, Sendable, Equatable {
    public let inviteCode: String
    public let inviteUrl: String
    public let expiresAt: String?

    public init(inviteCode: String, inviteUrl: String, expiresAt: String?) {
        self.inviteCode = inviteCode
        self.inviteUrl = inviteUrl
        self.expiresAt = expiresAt
    }
}

// MARK: - Accept outcome

/// What an accepted invite is known to have produced.
///
/// A 200 from `POST /book/me/pairs/accept/{code}` means the pairing exists, but
/// its `pair` row is the INVITER's item, whose `partnerId` is the accepting
/// reader (`_lib/pair-repo.ts:135-142, 212`), so it can never name the partner.
/// The partner comes from a fresh `GET /book/me/pairs` only.
public enum PairAcceptance: Sendable, Equatable {
    /// The partner, as the pairs list re-read after the accept reports them.
    case partner(ReadingPair)
    /// The invite was accepted, but the re-read failed or named nobody this
    /// app may show (for example the reader's own account). The accept is not
    /// a failure; the partner is simply not known yet.
    case partnerUnknown

    /// The re-read partner, if one is known.
    public var partner: ReadingPair? {
        if case .partner(let pair) = self { return pair }
        return nil
    }
}

// MARK: - Response envelopes

/// Decodes `GET /book/me/pairs`.
///
/// The deployed route returns a SINGLE active pairing as
/// `{pair: <stored item>|null, partner: <PII-safe summary>|null}`; the summary's
/// fields are merged into the one ``ReadingPair``. A `pairs` array (no deployed
/// route sends one) is still decoded lossily so one malformed row never blanks
/// the partners screen.
public struct PairsListResponse: Codable, Sendable {
    public let pairs: [ReadingPair]

    public init(pairs: [ReadingPair]) {
        self.pairs = pairs
    }

    private enum CodingKeys: String, CodingKey { case pairs, pair, partner }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.pairs) {
            self.pairs = try container.decodeLossy(ReadingPair.self, forKey: .pairs)
            return
        }
        // Deployed single-pair shape.
        guard let base = ((try? container.decodeIfPresent(ReadingPair.self, forKey: .pair)) ?? nil)
        else {
            self.pairs = []
            return
        }
        if let summary = (try? container.decodeIfPresent(PartnerSummary.self, forKey: .partner)) ?? nil {
            self.pairs = [base.merging(summary: summary)]
        } else {
            self.pairs = [base]
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pairs, forKey: .pairs)
    }
}

/// The 200 body of `POST /book/me/pairs/accept/{code}`
/// (`me/pairs/accept/[code]/route.ts:24`: `{pair, accepted: true}`). Only the
/// acknowledgement is read: the `pair` row names the accepting reader as
/// `partnerId` and is never used for partner identity.
public struct PairAcceptResponse: Codable, Sendable {
    public let accepted: Bool?
}

/// The 200 body of `POST /book/me/pairs/invite` (`me/pairs/invite/route.ts:23-27`).
public struct PairInviteResponse: Codable, Sendable {
    public let inviteCode: String
    public let inviteUrl: String
    public let expiresAt: String?

    public var invite: PairInvite {
        PairInvite(inviteCode: inviteCode, inviteUrl: inviteUrl, expiresAt: expiresAt)
    }
}

/// Acknowledgement returned after a nudge or delete (may carry no payload).
public struct PairAckResponse: Codable, Sendable {
    public let success: Bool?
}
