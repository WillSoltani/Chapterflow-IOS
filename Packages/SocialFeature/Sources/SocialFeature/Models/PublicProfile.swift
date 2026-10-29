/// A reading partner's public profile — the subset visible to other users.
///
/// Returned by `GET /book/users/{userId}/profile`. Source: the W1-BE-PROFILE-PREFS
/// route, backend base e2326db, `app/app/api/book/users/[userId]/profile/route.ts`
/// (`GET`, body `bookOk(buildPublicProfile(...))`), whose keys are fixed by
/// `_lib/public-profile-core.ts` `PUBLIC_PROFILE_FIELDS`: `userId`, `displayName`,
/// `avatarUrl`, the emoji avatar, `tier`, `currentStreak`, `booksFinished`,
/// `equippedFrame`, `equippedTheme`, `badgeCount`, `joinedAt`. Every key is
/// always sent; `userId`, `tier` and `badgeCount` are never `null`.
/// `currentStreak` and `booksFinished` are `null` unless the owner's privacy
/// toggle shows them (unknown, never 0). `avatarUrl`, `equippedFrame` and
/// `equippedTheme` are always `null` in v1: they are decoded and never drawn.
/// The emoji-avatar key is not modelled at all (OD-30): the decoder ignores
/// it, and the avatar is the initials. The route is absent on the deployed server until W8
/// (a 404, ``PublicProfileRefusal``). Pinned by `publicProfileDecodesW1Fixture`.
public struct PublicProfile: Codable, Sendable, Equatable {
    public let userId: String
    public let displayName: String?
    public let avatarUrl: String?
    public let tier: ProfileTier
    /// `nil` when the profile owner has hidden their streak (P7.8 privacy).
    public let currentStreak: Int?
    /// `nil` when the profile owner has hidden their books-finished count (P7.8 privacy).
    public let booksFinished: Int?
    public let equippedFrame: CosmeticItem?
    public let equippedTheme: CosmeticItem?
    public let badgeCount: Int
    public let joinedAt: String?

    public init(
        userId: String,
        displayName: String?,
        avatarUrl: String?,
        tier: ProfileTier,
        currentStreak: Int?,
        booksFinished: Int?,
        equippedFrame: CosmeticItem?,
        equippedTheme: CosmeticItem?,
        badgeCount: Int,
        joinedAt: String?
    ) {
        self.userId = userId
        self.displayName = displayName
        self.avatarUrl = avatarUrl
        self.tier = tier
        self.currentStreak = currentStreak
        self.booksFinished = booksFinished
        self.equippedFrame = equippedFrame
        self.equippedTheme = equippedTheme
        self.badgeCount = badgeCount
        self.joinedAt = joinedAt
    }

    /// Two-letter initials: the avatar (OD-30); `"?"` when there is no name.
    public var initials: String {
        guard let name = displayName, !name.isEmpty else { return "?" }
        let parts = name.split(separator: " ").prefix(2)
        return parts.compactMap { $0.first.map(String.init) }.joined().uppercased()
    }
}

/// Response envelope for `GET /book/users/{userId}/profile`.
public struct PublicProfileResponse: Codable, Sendable {
    public let profile: PublicProfile
}
