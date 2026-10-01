/// Current flow-points balance for the user.
///
/// Returned by `GET /book/me/flow-points`. P5.1 used only `balance` from
/// the dashboard aggregate; P5.4 fetches this endpoint directly for the
/// full ledger.
public struct FlowPointsState: Codable, Sendable, Equatable {
    public let balance: Int

    public init(balance: Int) {
        self.balance = balance
    }
}

/// Top-level response wrapper for `GET /book/me/flow-points`.
///
/// ## Deployed shape (authority: backend `ef6f6a7ee`)
/// `me/flow-points/route.ts:86-133`: `{summary: {balance, …}, rewards: […],
/// recentTransactions: […], referral: {…}, waysToEarn: […]}`. The canonical
/// flat `{balance, ledger, rewards}` cache shape also decodes; encoding stays
/// canonical. A body with no balance at all is a decode failure — the
/// balance is unknown, never 0. `referral` is not decoded (OD-11: referrals
/// are cut for v1), and the server sends no equipped-cosmetics state.
public struct FlowPointsResponse: Codable, Sendable {
    public let balance: Int
    /// Transaction history. `nil` when the server omits it.
    public let ledger: [FlowLedgerEntry]?
    /// The redeemable rewards with their server `status`. `nil` when omitted.
    public let rewards: [FlowPointsReward]?

    public init(
        balance: Int,
        ledger: [FlowLedgerEntry]? = nil,
        rewards: [FlowPointsReward]? = nil
    ) {
        self.balance = balance
        self.ledger = ledger
        self.rewards = rewards
    }

    private enum CodingKeys: String, CodingKey {
        case balance, ledger, rewards
        case summary, recentTransactions
    }

    private enum SummaryK: String, CodingKey { case balance }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let flat = container.decodeFirst(Int.self, keys: [.balance]) {
            self.balance = flat
        } else {
            let summary = try container.nestedContainer(keyedBy: SummaryK.self, forKey: .summary)
            self.balance = try summary.decode(Int.self, forKey: .balance)
        }
        // Ledger is optional; when present decode lossily so one bad entry
        // doesn't corrupt the whole response.
        if container.contains(.ledger) {
            self.ledger = try container.decodeLossy(FlowLedgerEntry.self, forKey: .ledger)
        } else if container.contains(.recentTransactions) {
            self.ledger = try container.decodeLossy(
                FlowLedgerEntry.self, forKey: .recentTransactions)
        } else {
            self.ledger = nil
        }
        self.rewards = container.contains(.rewards)
            ? try container.decodeLossy(FlowPointsReward.self, forKey: .rewards)
            : nil
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(balance, forKey: .balance)
        try container.encodeIfPresent(ledger, forKey: .ledger)
        try container.encodeIfPresent(rewards, forKey: .rewards)
    }
}

// MARK: - FlowPointsReward

/// One entry of `rewards[]` in `GET /book/me/flow-points`
/// (`me/flow-points/route.ts:43-66`; ids from `lib/flow-points-economy.ts:137-171`).
/// Redeemed with `POST /book/me/flow-points/redeem {rewardId}`.
public struct FlowPointsReward: Codable, Sendable, Equatable, Identifiable {
    public let rewardId: String
    public let name: String
    public let description: String?
    public let costPoints: Int?
    /// `book_slot` or `pro_pass` on the deployed server.
    public let type: String?
    public let status: FlowPointsRewardStatus
    public let pointsRemaining: Int?
    public let claimedAt: String?
    public let unavailableReason: String?

    public var id: String { rewardId }

    public init(
        rewardId: String,
        name: String,
        description: String? = nil,
        costPoints: Int? = nil,
        type: String? = nil,
        status: FlowPointsRewardStatus,
        pointsRemaining: Int? = nil,
        claimedAt: String? = nil,
        unavailableReason: String? = nil
    ) {
        self.rewardId = rewardId
        self.name = name
        self.description = description
        self.costPoints = costPoints
        self.type = type
        self.status = status
        self.pointsRemaining = pointsRemaining
        self.claimedAt = claimedAt
        self.unavailableReason = unavailableReason
    }
}

/// A reward's server `status`; a future value is `.unknown`, never `.available`.
public enum FlowPointsRewardStatus: Codable, Sendable, Equatable {
    case claimed
    case unavailable
    case available
    case locked
    case unknown(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "claimed":     self = .claimed
        case "unavailable": self = .unavailable
        case "available":   self = .available
        case "locked":      self = .locked
        default:            self = .unknown(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .claimed:        try container.encode("claimed")
        case .unavailable:    try container.encode("unavailable")
        case .available:      try container.encode("available")
        case .locked:         try container.encode("locked")
        case .unknown(let r): try container.encode(r)
        }
    }
}
