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
    /// The user's privacy preferences (P7.8). `nil` when the server hasn't returned
    /// them yet; treat as ``PrivacySettings/default`` in that case.
    public let privacySettings: PrivacySettings?

    public init(
        userId: String,
        displayName: String?,
        avatarUrl: String?,
        avatarEmoji: String?,
        equippedFrame: CosmeticItem? = nil,
        equippedTheme: CosmeticItem? = nil,
        joinedAt: String? = nil,
        privacySettings: PrivacySettings? = nil
    ) {
        self.userId = userId
        self.displayName = displayName
        self.avatarUrl = avatarUrl
        self.avatarEmoji = avatarEmoji
        self.equippedFrame = equippedFrame
        self.equippedTheme = equippedTheme
        self.joinedAt = joinedAt
        self.privacySettings = privacySettings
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
        case equippedFrame, equippedTheme, joinedAt, privacySettings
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
        privacySettings = c.decodeFirst(PrivacySettings.self, keys: [.privacySettings])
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

/// Fields the user may update via `PATCH /book/me/settings`.
///
/// All fields are optional — only the fields present in the encoded JSON are
/// applied by the server. Pass only the fields you want to change.
public struct UpdateSettingsBody: Encodable, Sendable, Equatable {
    public let displayName: String?
    public let avatarEmoji: String?
    /// Privacy-settings update (P7.8). When non-nil, the entire settings object
    /// is patched atomically on the server.
    public let privacySettings: PrivacySettings?

    public init(
        displayName: String? = nil,
        avatarEmoji: String? = nil,
        privacySettings: PrivacySettings? = nil
    ) {
        self.displayName = displayName
        self.avatarEmoji = avatarEmoji
        self.privacySettings = privacySettings
    }
}

/// Minimal acknowledgement from `PATCH /book/me/settings`.
/// We re-fetch the canonical profile after a successful patch.
struct SettingsUpdateResponse: Codable, Sendable {}
