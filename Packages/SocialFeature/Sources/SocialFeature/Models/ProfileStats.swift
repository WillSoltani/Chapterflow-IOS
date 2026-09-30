import Foundation
import Models

/// The figures the Profile tab states, each read from the route that owns it
/// (CR1-contract-decode-exhaustive-07, CR1-thin-feature-correctness-01).
///
/// `GET /book/me/profile` carries none of them (`me/profile/route.ts:272-293`
/// returns `{profile, identity, inferredLocation, updatedAt}`), so each figure
/// has its own lane:
///
/// | figure        | route                     | field                        |
/// |---------------|---------------------------|------------------------------|
/// | streak        | `GET /book/me/streak`     | `currentStreak`              |
/// | books         | `GET /book/me/progress`   | `summary.booksCompleted`     |
/// | Flow Points   | `GET /book/me/flow-points`| `summary.balance`            |
/// | tier          | `GET /book/me/tier`       | `currentTier`                |
/// | badge count   | `GET /book/me/badges`     | number of entries in `awards`|
///
/// `nil` is **unknown**, never zero: the route has not answered, failed, or
/// answered without that field as an integer. A figure is `0` only when the
/// server sent `0`.
public struct ProfileStats: Sendable, Equatable {
    public var currentStreak: Int?
    public var booksFinished: Int?
    public var flowPoints: Int?
    /// The tier exactly as the server named it, unknown raw values preserved.
    /// Whether a badge is drawn for it is the view's call
    /// (``ProfileTier/isRecognised``): an absent or unrecognised tier draws none.
    public var tier: ProfileTier?
    public var badgeCount: Int?

    public init(
        currentStreak: Int? = nil,
        booksFinished: Int? = nil,
        flowPoints: Int? = nil,
        tier: ProfileTier? = nil,
        badgeCount: Int? = nil
    ) {
        self.currentStreak = currentStreak
        self.booksFinished = booksFinished
        self.flowPoints = flowPoints
        self.tier = tier
        self.badgeCount = badgeCount
    }
}

/// The badges lane: the count the Badges header states and the earned awards
/// the preview draws, both from one `GET /book/me/badges`.
public struct ProfileBadgeAwards: Sendable {
    /// The number of entries in `awards`; `nil` when the body had no `awards`
    /// array (unknown, not zero).
    public let count: Int?
    /// The awards that decoded, for the preview icons. Lossy on purpose: one
    /// malformed award must not hide the others. The count does not come from
    /// here, so a dropped award never lowers the stated total.
    public let earned: [BadgeItem]

    public init(count: Int?, earned: [BadgeItem]) {
        self.count = count
        self.earned = earned
    }
}

// MARK: - Narrow decoders
//
// Each reads ONE field and ignores every other key, so a server that adds keys
// (W1-BE-PROFILE-PREFS adds `consistencyLast30` and `consistencyTimezone` to the
// streak body) changes nothing here. A field that is absent, `null`, or not an
// integer decodes to `nil`. These deliberately do not reuse
// `Models.StreakState` (it defaults a missing `currentStreak` to 0) or
// `Models.FlowPointsResponse` (it reads a top-level `balance` the route does not
// send).

/// `GET /book/me/streak`, `me/streak/route.ts:29-43`: reads `currentStreak`.
struct ProfileStreakStatResponse: Decodable, Sendable {
    let currentStreak: Int?

    private enum Keys: String, CodingKey { case currentStreak }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        currentStreak = try? container.decodeIfPresent(Int.self, forKey: .currentStreak)
    }
}

/// `GET /book/me/progress`, `me/progress/route.ts:40-41` with the summary from
/// `_lib/progress-repo.ts:458-476`: reads `summary.booksCompleted`.
struct ProfileBooksStatResponse: Decodable, Sendable {
    let booksCompleted: Int?

    private enum Keys: String, CodingKey { case summary }
    private enum SummaryKeys: String, CodingKey { case booksCompleted }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let summary = try? container.nestedContainer(keyedBy: SummaryKeys.self, forKey: .summary)
        booksCompleted = summary.flatMap { try? $0.decodeIfPresent(Int.self, forKey: .booksCompleted) }
    }
}

/// `GET /book/me/flow-points`, `me/flow-points/route.ts:83-104`: reads
/// `summary.balance`.
struct ProfileFlowPointsStatResponse: Decodable, Sendable {
    let balance: Int?

    private enum Keys: String, CodingKey { case summary }
    private enum SummaryKeys: String, CodingKey { case balance }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let summary = try? container.nestedContainer(keyedBy: SummaryKeys.self, forKey: .summary)
        balance = summary.flatMap { try? $0.decodeIfPresent(Int.self, forKey: .balance) }
    }
}

/// `GET /book/me/tier`, `me/tier/route.ts:23-34` with the fields from
/// `_lib/tier-repo.ts:394-420`: reads `currentTier`. The tier names are
/// `reader|analyst|synthesizer|polymath|luminary` (`tier-repo.ts:27-75`); any
/// other string is kept as `.unknown(raw)`.
struct ProfileTierStatResponse: Decodable, Sendable {
    let currentTier: ProfileTier?

    private enum Keys: String, CodingKey { case currentTier }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let raw = try? container.decodeIfPresent(String.self, forKey: .currentTier)
        currentTier = raw.map(ProfileTier.init(rawValue:))
    }
}

/// `GET /book/me/badges`, `me/badges/route.ts:29-35` with each award from
/// `_lib/book-metrics-repo.ts:161-186`: counts the entries of `awards`.
struct ProfileBadgeAwardsResponse: Decodable, Sendable {
    let awards: ProfileBadgeAwards

    private enum Keys: String, CodingKey { case awards }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let count = (try? container.nestedUnkeyedContainer(forKey: .awards))?.count
        let earned = count == nil
            ? []
            : ((try? container.decodeLossy(BadgeItem.self, forKey: .awards)) ?? [])
        awards = ProfileBadgeAwards(count: count, earned: earned.filter(\.isEarned))
    }
}
