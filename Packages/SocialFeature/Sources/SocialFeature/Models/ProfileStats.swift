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

// MARK: - Partner visibility (`settings.privacy.publicProfile`)

/// The two things a reading partner may see that the server stores and acts on:
/// `settings.privacy.publicProfile.showStreak` and `.showBooksFinished`
/// (W1-BE-PROFILE-PREFS; OD-30 keeps exactly these two).
///
/// Read from `GET /book/me/settings` and saved with `PATCH /book/me/settings`.
/// An absent key is `false`, as the server treats it.
public struct PartnerVisibility: Sendable, Equatable {
    public var showStreak: Bool
    public var showBooksFinished: Bool

    public init(showStreak: Bool, showBooksFinished: Bool) {
        self.showStreak = showStreak
        self.showBooksFinished = showBooksFinished
    }
}

/// `GET /book/me/settings` (`me/settings/route.ts:81-91`) and the `PATCH` answer
/// (`:171-174`, the MERGED stored object): reads `settings.privacy.publicProfile`.
///
/// `settings` must be present (`null` means nothing stored: both off). A
/// missing `privacy`, `publicProfile` or toggle key, or `null`, is off. A body
/// without `settings`, or a value of the wrong type, does not decode: what the
/// server stored is then unknown, and unknown is not "off".
struct PartnerVisibilitySettingsResponse: Decodable, Sendable {
    let visibility: PartnerVisibility

    private enum Keys: String, CodingKey { case settings }
    private enum SettingsKeys: String, CodingKey { case privacy }
    private enum PrivacyKeys: String, CodingKey { case publicProfile }
    private enum PublicProfileKeys: String, CodingKey { case showStreak, showBooksFinished }

    init(from decoder: any Decoder) throws {
        let root = try decoder.container(keyedBy: Keys.self)
        guard root.contains(.settings) else {
            throw DecodingError.keyNotFound(
                Keys.settings,
                DecodingError.Context(codingPath: root.codingPath, debugDescription: "no settings key")
            )
        }
        guard try !root.decodeNil(forKey: .settings) else {
            visibility = PartnerVisibility(showStreak: false, showBooksFinished: false)
            return
        }
        let settings = try root.nestedContainer(keyedBy: SettingsKeys.self, forKey: .settings)
        guard settings.contains(.privacy), try !settings.decodeNil(forKey: .privacy) else {
            visibility = PartnerVisibility(showStreak: false, showBooksFinished: false)
            return
        }
        let privacy = try settings.nestedContainer(keyedBy: PrivacyKeys.self, forKey: .privacy)
        guard privacy.contains(.publicProfile), try !privacy.decodeNil(forKey: .publicProfile) else {
            visibility = PartnerVisibility(showStreak: false, showBooksFinished: false)
            return
        }
        let publicProfile = try privacy.nestedContainer(keyedBy: PublicProfileKeys.self, forKey: .publicProfile)
        visibility = PartnerVisibility(
            showStreak: try publicProfile.decodeIfPresent(Bool.self, forKey: .showStreak) ?? false,
            showBooksFinished: try publicProfile.decodeIfPresent(Bool.self, forKey: .showBooksFinished) ?? false
        )
    }
}

/// The body that saves partner visibility: exactly
/// `{"settings":{"privacy":{"publicProfile":{"showStreak":b,"showBooksFinished":b}}}}`.
///
/// `privacy` is an allowed settings key (`me/settings/route.ts:23-38`) and the
/// route deep-merges it (`mergeSettings`, `:64-79`), so the reader's other
/// privacy settings are untouched. No other key is ever sent (invariant 23).
struct PartnerVisibilityPatchBody: Encodable, Sendable {
    let visibility: PartnerVisibility

    private enum Keys: String, CodingKey { case settings }
    private enum SettingsKeys: String, CodingKey { case privacy }
    private enum PrivacyKeys: String, CodingKey { case publicProfile }
    private enum PublicProfileKeys: String, CodingKey { case showStreak, showBooksFinished }

    func encode(to encoder: any Encoder) throws {
        var root = encoder.container(keyedBy: Keys.self)
        var settings = root.nestedContainer(keyedBy: SettingsKeys.self, forKey: .settings)
        var privacy = settings.nestedContainer(keyedBy: PrivacyKeys.self, forKey: .privacy)
        var publicProfile = privacy.nestedContainer(keyedBy: PublicProfileKeys.self, forKey: .publicProfile)
        try publicProfile.encode(visibility.showStreak, forKey: .showStreak)
        try publicProfile.encode(visibility.showBooksFinished, forKey: .showBooksFinished)
    }
}
