/// The authenticated reader's own profile identity, from `GET /book/me/profile`.
///
/// Identity only: the account id, the display name and the avatar. The route
/// sends no tier, streak, books, Flow Points or badge figure
/// (`me/profile/route.ts:272-293`), so this type has no place for one and
/// cannot invent one (CR1-thin-feature-correctness-01). The Profile tab reads
/// each figure from the route that owns it (``ProfileStats``).
public struct OwnProfile: Codable, Sendable, Equatable {
    public let userId: String
    public let displayName: String?
    public let avatarUrl: String?
    /// An emoji chosen as the user's avatar (e.g. "📚"). Takes precedence over initials.
    public let avatarEmoji: String?
    public let equippedFrame: CosmeticItem?
    public let equippedTheme: CosmeticItem?
    /// ISO-8601 timestamp when the account was created.
    public let joinedAt: String?

    public init(
        userId: String,
        displayName: String?,
        avatarUrl: String?,
        avatarEmoji: String?,
        equippedFrame: CosmeticItem? = nil,
        equippedTheme: CosmeticItem? = nil,
        joinedAt: String? = nil
    ) {
        self.userId = userId
        self.displayName = displayName
        self.avatarUrl = avatarUrl
        self.avatarEmoji = avatarEmoji
        self.equippedFrame = equippedFrame
        self.equippedTheme = equippedTheme
        self.joinedAt = joinedAt
    }

    /// Two-letter initials derived from the display name, used as the avatar fallback.
    public var initials: String {
        guard let name = displayName, !name.isEmpty else { return "?" }
        let parts = name.split(separator: " ").prefix(2)
        return parts.compactMap { $0.first.map(String.init) }.joined().uppercased()
    }

    // MARK: - Wire-shape tolerance (contract reconciliation)
    // Only `userId` is required. Stat keys in a body are ignored: a figure is
    // stated only from its own route, never from this one.

    private enum WireKeys: String, CodingKey {
        case userId, displayName, avatarUrl, avatarEmoji
        case equippedFrame, equippedTheme, joinedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        userId = try c.decodeRequiredFirst(String.self, keys: [.userId])
        displayName = c.decodeFirst(String.self, keys: [.displayName])
        avatarUrl = c.decodeFirst(String.self, keys: [.avatarUrl])
        avatarEmoji = c.decodeFirst(String.self, keys: [.avatarEmoji])
        equippedFrame = c.decodeFirst(CosmeticItem.self, keys: [.equippedFrame])
        equippedTheme = c.decodeFirst(CosmeticItem.self, keys: [.equippedTheme])
        joinedAt = c.decodeFirst(String.self, keys: [.joinedAt])
    }
}

/// Response envelope for `GET /book/me/profile`.
///
/// ## Wire-shape tolerance (contract reconciliation)
/// The deployed route returns `{profile: <settings>|null, identity: {sub,
/// displayName, …}, inferredLocation, updatedAt}` (`me/profile/route.ts:272-293`).
/// The `profile` object is the user's PROFILE SETTINGS (null for a fresh
/// account) and the account identity lives under `identity`, whose `sub` is
/// required: a body without it fails to decode (fail-closed, pinned by
/// `BackendOwnedAuthorityContractTests`). The legacy canonical
/// `{profile: {userId, …}}` shape still decodes its identity fields.
///
/// In EVERY shape the result is identity only. No tier, streak, books, points
/// or badge figure is read or synthesized here; ``ProfileStats`` carries them
/// from their own routes.
public struct OwnProfileResponse: Codable, Sendable {
    public let profile: OwnProfile

    public init(profile: OwnProfile) {
        self.profile = profile
    }

    private enum WireKeys: String, CodingKey { case profile, identity }
    private enum IdentityK: String, CodingKey { case sub, displayName }
    private enum SettingsK: String, CodingKey { case displayName, avatarEmoji, avatarUrl }

    public init(from decoder: any Decoder) throws {
        let root = try decoder.container(keyedBy: WireKeys.self)
        // Canonical: {profile: {userId, …}}.
        if let canonical = ((try? root.decodeIfPresent(OwnProfile.self, forKey: .profile)) ?? nil) {
            self.profile = canonical
            return
        }
        // Deployed: identity + optional settings.
        let identity = try root.nestedContainer(keyedBy: IdentityK.self, forKey: .identity)
        let sub = try identity.decode(String.self, forKey: .sub)
        let identityName = ((try? identity.decodeIfPresent(String.self, forKey: .displayName)) ?? nil)
        let settings = try? root.nestedContainer(keyedBy: SettingsK.self, forKey: .profile)
        let settingsName = settings.flatMap {
            ((try? $0.decodeIfPresent(String.self, forKey: .displayName)) ?? nil)
        }
        self.profile = OwnProfile(
            userId: sub,
            displayName: settingsName ?? identityName,
            avatarUrl: settings.flatMap {
                ((try? $0.decodeIfPresent(String.self, forKey: .avatarUrl)) ?? nil)
            },
            avatarEmoji: settings.flatMap {
                ((try? $0.decodeIfPresent(String.self, forKey: .avatarEmoji)) ?? nil)
            }
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var root = encoder.container(keyedBy: WireKeys.self)
        try root.encode(profile, forKey: .profile)
    }
}

// MARK: - Display-name save (`PATCH /book/me/profile`)

/// The body that saves the display name: exactly
/// `{"profile":{"displayName":"<trimmed>"}}`.
///
/// The deployed route reads `profile` (`me/profile/route.ts:320-323`). The
/// settings route rejects a top-level `displayName` as an unknown key
/// (`me/settings/route.ts:110-120`), so the name never goes there (CL-005).
public struct ProfileDisplayNamePatchBody: Encodable, Sendable, Equatable {
    public let displayName: String

    public init(displayName: String) {
        self.displayName = displayName
    }

    private enum RootKeys: String, CodingKey { case profile }
    private enum ProfileKeys: String, CodingKey { case displayName }

    public func encode(to encoder: any Encoder) throws {
        var root = encoder.container(keyedBy: RootKeys.self)
        var profile = root.nestedContainer(keyedBy: ProfileKeys.self, forKey: .profile)
        try profile.encode(displayName, forKey: .displayName)
    }
}

/// What a display-name save left on the server.
public struct DisplayNameUpdate: Sendable, Equatable {
    /// The profile identity the route answered with.
    public let profile: OwnProfile
    /// The response's `profile.displayName`: the name the server STORED, or
    /// `nil` when it stored none. The save is confirmed only when this equals
    /// the name that was sent: the route drops what it does not store without
    /// an error, so a 200 alone confirms nothing.
    public let storedDisplayName: String?

    public init(profile: OwnProfile, storedDisplayName: String?) {
        self.profile = profile
        self.storedDisplayName = storedDisplayName
    }
}

/// The answer to `PATCH /book/me/profile`: the GET shape (`me/profile/route.ts:490`
/// calls `buildProfileResponse`), read for the identity AND the stored
/// `profile.displayName` the save is confirmed against.
struct OwnProfilePatchResponse: Decodable, Sendable {
    let update: DisplayNameUpdate

    private enum Keys: String, CodingKey { case profile }
    private enum StoredKeys: String, CodingKey { case displayName }

    init(from decoder: any Decoder) throws {
        let identity = try OwnProfileResponse(from: decoder)
        let root = try decoder.container(keyedBy: Keys.self)
        let stored = try? root.nestedContainer(keyedBy: StoredKeys.self, forKey: .profile)
        let storedName = stored.flatMap { ((try? $0.decodeIfPresent(String.self, forKey: .displayName)) ?? nil) }
        update = DisplayNameUpdate(profile: identity.profile, storedDisplayName: storedName)
    }
}

// MARK: - Partner-visibility save (`PATCH /book/me/settings`)

/// The body the generic `Endpoints.updateSettings` sends to save partner
/// visibility: exactly
/// `{"settings":{"privacy":{"publicProfile":{"showStreak":b,"showBooksFinished":b}}}}`.
///
/// `privacy` is an allowed settings key (`me/settings/route.ts:23-38`) and the
/// route deep-merges it (`mergeSettings`, `:64-79`), so the reader's other
/// privacy settings are untouched. The top-level `displayName`, `avatarEmoji`
/// and `privacySettings` this type used to send are rejected by that route as
/// unknown keys (`:110-120`); no other key is ever sent (CL-005 iOS half,
/// invariants 22-23).
struct UpdateSettingsBody: Encodable, Sendable, Equatable {
    let showStreak: Bool
    let showBooksFinished: Bool

    init(_ visibility: PartnerVisibility) {
        showStreak = visibility.showStreak
        showBooksFinished = visibility.showBooksFinished
    }

    private enum Keys: String, CodingKey { case settings }
    private enum SettingsKeys: String, CodingKey { case privacy }
    private enum PrivacyKeys: String, CodingKey { case publicProfile }
    private enum PublicProfileKeys: String, CodingKey { case showStreak, showBooksFinished }

    func encode(to encoder: any Encoder) throws {
        var root = encoder.container(keyedBy: Keys.self)
        var settings = root.nestedContainer(keyedBy: SettingsKeys.self, forKey: .settings)
        var privacy = settings.nestedContainer(keyedBy: PrivacyKeys.self, forKey: .privacy)
        var publicProfile = privacy.nestedContainer(keyedBy: PublicProfileKeys.self, forKey: .publicProfile)
        try publicProfile.encode(showStreak, forKey: .showStreak)
        try publicProfile.encode(showBooksFinished, forKey: .showBooksFinished)
    }
}
