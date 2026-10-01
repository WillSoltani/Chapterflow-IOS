import Testing
import Foundation
import Models
@testable import SocialFeature

// MARK: - Deployed-shape contract tests (social endpoints)
//
// Shapes derived from the DEPLOYED server code at production sha 19b44fac.
// Provenance per suite. See docs/API-CONTRACT-MISMATCH-AND-RECONCILIATION-PLAN.md.

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder.chapterFlow.decode(T.self, from: Data(json.utf8))
}

/// The figure names an own-profile decode must never state: the route sends
/// none of them (`me/profile/route.ts:272-293`), so each is unknown after the
/// decode. Read by reflection so the check holds whatever shape `OwnProfile`
/// takes: a stored figure that is present — `.reader`, `0`, anything — fails it.
private let ownProfileFigureNames: Set<String> = [
    "tier", "tierProgress", "currentStreak", "longestStreak",
    "booksFinished", "flowPoints", "badgeCount",
]

/// The figures `profile` states, by name, with their values.
private func statedFigures(of profile: OwnProfile) -> [String: String] {
    var stated: [String: String] = [:]
    for child in Mirror(reflecting: profile).children {
        guard let name = child.label, ownProfileFigureNames.contains(name) else { continue }
        let value = Mirror(reflecting: child.value)
        let isAbsent = value.displayStyle == .optional && value.children.isEmpty
        if !isAbsent { stated[name] = String(describing: child.value) }
    }
    return stated
}

// Provenance: app/app/api/book/me/profile/route.ts:280-292 + _lib/identity.ts:5-15.
@Suite("Deployed shape — GET /book/me/profile (SocialFeature)")
struct DeployedProfileTests {

    @Test("null profile + identity yields an OwnProfile from identity.sub, with no figure")
    func nullProfileSynthesis() throws {
        let payload = #"""
        {"profile":null,
         "identity":{"sub":"user-123","email":"a@b.c","emailVerified":true,
           "displayName":"Will","authDisplayName":"Will","profileDisplayName":null,
           "givenName":"Will","familyName":null,"preferredUsername":null,
           "source":"cognito"},
         "inferredLocation":null,"updatedAt":null}
        """#
        let response = try decode(OwnProfileResponse.self, payload)
        #expect(response.profile.userId == "user-123")
        #expect(response.profile.displayName == "Will")
        // Target A (CR1-thin-feature-correctness-01): these two lines used to
        // pin the defect (`tier == .reader`, `flowPoints == 0`, figures the
        // route never sent). Nothing overlays them, so every figure is absent.
        #expect(statedFigures(of: response.profile).isEmpty)
    }

    /// Target A. The deployed body, copied from `buildProfileResponse`
    /// (`me/profile/route.ts:272-293`; identity from `_lib/identity.ts:44-56`,
    /// `source:"profile"`), decodes to identity only. Tier, current and longest
    /// streak, books finished, Flow Points and badge count are ABSENT — not 0
    /// and not `.reader` — and so are they for every other shape the decoder
    /// accepts, including a body that carries figures.
    @Test("the deployed profile body leaves every figure unknown, in every body shape")
    func deployedProfileLeavesEveryStatUnknown() throws {
        let deployed = #"""
        {"profile":{"displayName":"Reader Will"},
         "identity":{"sub":"user-123","email":null,"emailVerified":false,
           "displayName":"Reader Will","authDisplayName":null,"profileDisplayName":"Reader Will",
           "givenName":null,"familyName":null,"preferredUsername":null,"source":"profile"},
         "inferredLocation":null,"updatedAt":"2026-07-09T10:00:00Z"}
        """#
        let fresh = #"""
        {"profile":null,
         "identity":{"sub":"user-456","email":null,"emailVerified":false,
           "displayName":"Fresh","authDisplayName":"Fresh","profileDisplayName":null,
           "givenName":null,"familyName":null,"preferredUsername":null,"source":"cognito"},
         "inferredLocation":null,"updatedAt":null}
        """#
        let withFigures = #"""
        {"profile":{"userId":"u1","displayName":"W","tier":"analyst","tierProgress":0.5,
          "currentStreak":3,"longestStreak":9,"booksFinished":4,"flowPoints":120,"badgeCount":7}}
        """#

        let profile = try decode(OwnProfileResponse.self, deployed).profile
        #expect(profile.userId == "user-123")
        #expect(profile.displayName == "Reader Will")
        #expect(profile.avatarUrl == nil)
        #expect(profile.avatarEmoji == nil)

        for (shape, body) in [("deployed", deployed), ("fresh account", fresh), ("with figures", withFigures)] {
            let decoded = try decode(OwnProfileResponse.self, body).profile
            #expect(statedFigures(of: decoded).isEmpty, "\(shape): \(statedFigures(of: decoded))")
        }
    }

    @Test("profile settings override the identity display name")
    func settingsNameWins() throws {
        let payload = #"""
        {"profile":{"displayName":"Reader Will","avatarEmoji":"📚"},
         "identity":{"sub":"user-123","email":null,"emailVerified":false,
           "displayName":"Will","authDisplayName":null,"profileDisplayName":"Reader Will",
           "givenName":null,"familyName":null,"preferredUsername":null,
           "source":"profile"},
         "inferredLocation":null,"updatedAt":"2026-07-09T10:00:00Z"}
        """#
        let response = try decode(OwnProfileResponse.self, payload)
        #expect(response.profile.displayName == "Reader Will")
        #expect(response.profile.avatarEmoji == "📚")
    }

    @Test("the canonical {profile:{userId,…}} shape still decodes its identity, and no figure")
    func canonicalStillDecodes() throws {
        let payload = #"""
        {"profile":{"userId":"u1","displayName":"W","avatarUrl":null,"avatarEmoji":null,
          "tier":"analyst","tierProgress":0.5,"currentStreak":3,"longestStreak":9,
          "booksFinished":4,"flowPoints":120,"equippedFrame":null,"equippedTheme":null,
          "badgeCount":7,"joinedAt":"2026-06-01T00:00:00Z"}}
        """#
        let response = try decode(OwnProfileResponse.self, payload)
        #expect(response.profile.userId == "u1")
        #expect(response.profile.displayName == "W")
        // These used to assert `tier == .analyst` and `booksFinished == 4`: a
        // figure read from the profile route, which never sends one. Figures
        // come only from their own routes (ProfileStatsTests).
        #expect(statedFigures(of: response.profile).isEmpty)
    }
}

// Provenance: app/app/api/book/me/pairs/route.ts:10-21 + types.ts:1015-1023.
@Suite("Deployed shape — GET /book/me/pairs (SocialFeature)")
struct DeployedPairsTests {

    @Test("the single {pair, partner} shape becomes a one-element pairs list")
    func singlePairDecodes() throws {
        let payload = #"""
        {"pair":{"userId":"u1","partnerId":"u2","pairedAt":"2026-07-01T00:00:00Z",
          "status":"active","createdAt":"2026-07-01T00:00:00Z",
          "updatedAt":"2026-07-01T00:00:00Z"},
         "partner":{"displayName":"Ada"}}
        """#
        let response = try decode(PairsListResponse.self, payload)
        #expect(response.pairs.count == 1)
        let pair = try #require(response.pairs.first)
        #expect(pair.partnerId == "u2")
        #expect(pair.partnerDisplayName == "Ada") // merged from the partner summary
        #expect(pair.status == .active)
    }

    @Test("no active pair → empty list")
    func nullPairDecodes() throws {
        let response = try decode(PairsListResponse.self, #"{"pair":null,"partner":null}"#)
        #expect(response.pairs.isEmpty)
    }

    @Test("an 'ended' pair maps to .expired")
    func endedMapsToExpired() throws {
        let payload = #"""
        {"pair":{"userId":"u1","partnerId":"u2","pairedAt":"2026-07-01T00:00:00Z",
          "status":"ended","createdAt":"2026-07-01T00:00:00Z",
          "updatedAt":"2026-07-02T00:00:00Z"},
         "partner":null}
        """#
        let response = try decode(PairsListResponse.self, payload)
        #expect(response.pairs.first?.status == .expired)
    }

    @Test("the canonical {pairs:[…]} list still decodes")
    func canonicalListStillDecodes() throws {
        let payload = #"""
        {"pairs":[{"partnerId":"u9","partnerDisplayName":"Zoe","partnerAvatarUrl":null,
          "partnerAvatarEmoji":null,"partnerTier":"reader","partnerCurrentStreak":2,
          "partnerBooksFinished":1,"status":"active","pairedAt":null}]}
        """#
        let response = try decode(PairsListResponse.self, payload)
        #expect(response.pairs.count == 1)
        #expect(response.pairs.first?.partnerDisplayName == "Zoe")
    }
}

// SAFETY-CRITICAL (red-team finding): a blocked user must never appear
// unblocked because the blocklist decoded to empty over a key rename.
@Suite("Deployed shape — GET /book/me/blocks (SocialFeature)")
struct DeployedBlockedUsersTests {

    @Test("id-keyed blocked users still decode (house-style rename)")
    func idKeyedBlocklistDecodes() throws {
        let payload = #"""
        {"blockedUsers":[{"id":"u2","blockedAt":"2026-07-01T00:00:00Z"},
                         {"blockedUserId":"u3"}]}
        """#
        let response = try decode(BlockedUsersResponse.self, payload)
        #expect(response.blockedUsers.count == 2)
        #expect(response.blockedUsers.map(\.userId).sorted() == ["u2", "u3"])
    }

    @Test("canonical userId-keyed blocklist still decodes")
    func canonicalBlocklistDecodes() throws {
        let payload = #"{"blockedUsers":[{"userId":"u2","blockedAt":null}]}"#
        let response = try decode(BlockedUsersResponse.self, payload)
        #expect(response.blockedUsers.first?.userId == "u2")
    }
}

// Provenance: the W1-BE-PROFILE-PREFS route, backend base e2326db
// `app/app/api/book/users/[userId]/profile/route.ts` (GET; the body is
// `bookOk(buildPublicProfile(...))`, its keys fixed by
// `_lib/public-profile-core.ts` `PUBLIC_PROFILE_FIELDS`: userId, displayName,
// avatarUrl, avatarEmoji, tier, currentStreak, booksFinished, equippedFrame,
// equippedTheme, badgeCount, joinedAt). The fixture is the 200 body copied
// verbatim from `PLAN/state/waves/packages/W1-BE-PROFILE-PREFS.md` ("New:
// `GET /book/users/{userId}/profile`"). The route is absent on the deployed
// server (`ef6f6a7ee`) until W8, which answers 404 (LiveHTTPSurfaceTests).
@Suite("W1 shape — GET /book/users/{userId}/profile (SocialFeature)")
struct DeployedPublicProfileTests {

    static let w1Fixture = #"""
    {"profile":{"userId":"user-partner-synthetic","displayName":"Synthetic Partner","avatarUrl":null,"avatarEmoji":null,"tier":"analyst","currentStreak":null,"booksFinished":null,"equippedFrame":null,"equippedTheme":null,"badgeCount":3,"joinedAt":"2026-01-01T00:00:00.000Z"}}
    """#

    /// Target K. The W1 200 body decodes as sent: every figure the owner hid is
    /// `nil` (unknown, never 0), and the v1 cosmetic fields are `nil`.
    @Test("the W1 public-profile 200 body decodes verbatim")
    func publicProfileDecodesW1Fixture() throws {
        let profile = try decode(PublicProfileResponse.self, Self.w1Fixture).profile
        #expect(profile.userId == "user-partner-synthetic")
        #expect(profile.displayName == "Synthetic Partner")
        #expect(profile.tier == .analyst)
        #expect(profile.badgeCount == 3)
        #expect(profile.joinedAt == "2026-01-01T00:00:00.000Z")
        #expect(profile.currentStreak == nil, "a hidden streak is unknown, never 0")
        #expect(profile.booksFinished == nil, "a hidden books figure is unknown, never 0")
        #expect(profile.avatarUrl == nil)
        #expect(profile.avatarEmoji == nil)
        #expect(profile.equippedFrame == nil)
        #expect(profile.equippedTheme == nil)
    }
}
