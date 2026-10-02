/// The user's tier progress, as `GET /book/me/tier` sends it.
///
/// ## Deployed shape (authority: backend `ef6f6a7ee`)
/// `me/tier/route.ts:16-36` spreads `computeTierProgress`
/// (`_lib/tier-repo.ts:374-434`) at the TOP LEVEL and adds a `tiers` ladder:
/// `{currentTier, currentTierDisplay, loopsCompleted, avgQuizScore,
/// categoriesExplored, nextTier: {…}|null, tiers: [{…}]}`.
/// `nextTier` is an OBJECT of per-metric progress, and `null` only at the top
/// tier (`luminary`). The server sends no overall-progress fraction and no
/// promotion flag, so this model has neither: a client must not invent them.
///
/// Every metric is optional: a body that omits one leaves it unknown, never 0
/// (the synthetic registry fixture `tier.post` carries only `currentTier`).
public struct TierState: Codable, Sendable, Equatable {

    /// The user's current tier (an unknown server tier decodes to `.unknown`).
    public let currentTier: TierKey
    /// The server's display name for the current tier, when sent.
    public let currentTierDisplay: String?
    /// Learning loops completed, when sent.
    public let loopsCompleted: Int?
    /// Average quiz score (0–100, server-rounded), when sent.
    public let avgQuizScore: Int?
    /// Distinct categories explored, when sent.
    public let categoriesExplored: Int?
    /// The per-metric progress toward the next tier. `nil` either at the top
    /// tier (see ``isTopTier``) or when the body did not say.
    public let nextTier: TierNextProgress?
    /// `true` only when the server SENT `nextTier: null`: the user is at the
    /// top tier. An absent or unreadable `nextTier` is unknown, not the top.
    public let isTopTier: Bool
    /// The server's tier ladder (`tiers`), or `nil` when it was not sent.
    public let tiers: [TierLadderEntry]?

    public init(
        currentTier: TierKey,
        currentTierDisplay: String? = nil,
        loopsCompleted: Int? = nil,
        avgQuizScore: Int? = nil,
        categoriesExplored: Int? = nil,
        nextTier: TierNextProgress? = nil,
        isTopTier: Bool = false,
        tiers: [TierLadderEntry]? = nil
    ) {
        self.currentTier = currentTier
        self.currentTierDisplay = currentTierDisplay
        self.loopsCompleted = loopsCompleted
        self.avgQuizScore = avgQuizScore
        self.categoriesExplored = categoriesExplored
        self.nextTier = isTopTier ? nil : nextTier
        self.isTopTier = isTopTier
        self.tiers = tiers
    }

    private enum CodingKeys: String, CodingKey {
        case currentTier, currentTierDisplay, loopsCompleted, avgQuizScore
        case categoriesExplored, nextTier, tiers
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        currentTier = try c.decode(TierKey.self, forKey: .currentTier)
        currentTierDisplay = c.decodeFirst(String.self, keys: [.currentTierDisplay])
        loopsCompleted = c.decodeFirst(Int.self, keys: [.loopsCompleted])
        avgQuizScore = c.decodeFirst(Int.self, keys: [.avgQuizScore])
        categoriesExplored = c.decodeFirst(Int.self, keys: [.categoriesExplored])
        // `null` is the server saying "top tier"; absent, or a shape this
        // client cannot read, is unknown — never the top tier.
        if c.contains(.nextTier), (try? c.decodeNil(forKey: .nextTier)) == true {
            nextTier = nil
            isTopTier = true
        } else {
            nextTier = c.decodeFirst(TierNextProgress.self, keys: [.nextTier])
            isTopTier = false
        }
        tiers = c.contains(.tiers) ? try? c.decodeLossy(TierLadderEntry.self, forKey: .tiers) : nil
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(currentTier, forKey: .currentTier)
        try c.encodeIfPresent(currentTierDisplay, forKey: .currentTierDisplay)
        try c.encodeIfPresent(loopsCompleted, forKey: .loopsCompleted)
        try c.encodeIfPresent(avgQuizScore, forKey: .avgQuizScore)
        try c.encodeIfPresent(categoriesExplored, forKey: .categoriesExplored)
        if isTopTier {
            try c.encodeNil(forKey: .nextTier)
        } else {
            try c.encodeIfPresent(nextTier, forKey: .nextTier)
        }
        try c.encodeIfPresent(tiers, forKey: .tiers)
    }
}

// MARK: - TierNextProgress

/// `nextTier` in the tier body (`_lib/tier-repo.ts:394-405`): what the next
/// tier requires and how far the user is, metric by metric, as the server
/// computed it. Only `name` is required; every number is the server's.
public struct TierNextProgress: Codable, Sendable, Equatable {
    public let name: TierKey
    public let displayName: String?
    public let loopsRequired: Int?
    public let loopsRemaining: Int?
    /// 0–100, server-rounded and clamped.
    public let loopsPercent: Int?
    public let avgScoreRequired: Int?
    public let avgScoreMet: Bool?
    public let categoriesRequired: Int?
    public let categoriesRemaining: Int?
    /// 0–100, server-rounded and clamped.
    public let categoriesPercent: Int?

    public init(
        name: TierKey,
        displayName: String? = nil,
        loopsRequired: Int? = nil,
        loopsRemaining: Int? = nil,
        loopsPercent: Int? = nil,
        avgScoreRequired: Int? = nil,
        avgScoreMet: Bool? = nil,
        categoriesRequired: Int? = nil,
        categoriesRemaining: Int? = nil,
        categoriesPercent: Int? = nil
    ) {
        self.name = name
        self.displayName = displayName
        self.loopsRequired = loopsRequired
        self.loopsRemaining = loopsRemaining
        self.loopsPercent = loopsPercent
        self.avgScoreRequired = avgScoreRequired
        self.avgScoreMet = avgScoreMet
        self.categoriesRequired = categoriesRequired
        self.categoriesRemaining = categoriesRemaining
        self.categoriesPercent = categoriesPercent
    }

    private enum CodingKeys: String, CodingKey {
        case name, displayName, loopsRequired, loopsRemaining, loopsPercent
        case avgScoreRequired, avgScoreMet, categoriesRequired, categoriesRemaining, categoriesPercent
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(TierKey.self, forKey: .name)
        displayName = c.decodeFirst(String.self, keys: [.displayName])
        loopsRequired = c.decodeFirst(Int.self, keys: [.loopsRequired])
        loopsRemaining = c.decodeFirst(Int.self, keys: [.loopsRemaining])
        loopsPercent = c.decodeFirst(Int.self, keys: [.loopsPercent])
        avgScoreRequired = c.decodeFirst(Int.self, keys: [.avgScoreRequired])
        avgScoreMet = c.decodeFirst(Bool.self, keys: [.avgScoreMet])
        categoriesRequired = c.decodeFirst(Int.self, keys: [.categoriesRequired])
        categoriesRemaining = c.decodeFirst(Int.self, keys: [.categoriesRemaining])
        categoriesPercent = c.decodeFirst(Int.self, keys: [.categoriesPercent])
    }
}

// MARK: - TierLadderEntry

/// One row of the server's `tiers` ladder (`me/tier/route.ts:25-33`).
public struct TierLadderEntry: Codable, Sendable, Equatable {
    public let name: TierKey
    public let displayName: String?
    public let loopsRequired: Int?
    public let avgScoreRequired: Int?
    public let categoriesRequired: Int?
    public let identityStatement: String?
    /// Whether the server says the user has reached this tier; `nil` = unknown.
    public let reached: Bool?

    public init(
        name: TierKey,
        displayName: String? = nil,
        loopsRequired: Int? = nil,
        avgScoreRequired: Int? = nil,
        categoriesRequired: Int? = nil,
        identityStatement: String? = nil,
        reached: Bool? = nil
    ) {
        self.name = name
        self.displayName = displayName
        self.loopsRequired = loopsRequired
        self.avgScoreRequired = avgScoreRequired
        self.categoriesRequired = categoriesRequired
        self.identityStatement = identityStatement
        self.reached = reached
    }

    private enum CodingKeys: String, CodingKey {
        case name, displayName, loopsRequired, avgScoreRequired, categoriesRequired
        case identityStatement, reached
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(TierKey.self, forKey: .name)
        displayName = c.decodeFirst(String.self, keys: [.displayName])
        loopsRequired = c.decodeFirst(Int.self, keys: [.loopsRequired])
        avgScoreRequired = c.decodeFirst(Int.self, keys: [.avgScoreRequired])
        categoriesRequired = c.decodeFirst(Int.self, keys: [.categoriesRequired])
        identityStatement = c.decodeFirst(String.self, keys: [.identityStatement])
        reached = c.decodeFirst(Bool.self, keys: [.reached])
    }
}

// MARK: - TierResponse

/// Response wrapper for `GET /book/me/tier`.
///
/// The deployed route sends the tier FLAT (see ``TierState``); the canonical
/// cache shape is `{tier: {…}}`. Both decode; encoding stays canonical.
public struct TierResponse: Codable, Sendable {
    public let tier: TierState

    public init(tier: TierState) {
        self.tier = tier
    }

    private enum CodingKeys: String, CodingKey { case tier }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let wrapped = container.decodeFirst(TierState.self, keys: [.tier]) {
            self.tier = wrapped
        } else {
            self.tier = try TierState(from: decoder)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tier, forKey: .tier)
    }
}
