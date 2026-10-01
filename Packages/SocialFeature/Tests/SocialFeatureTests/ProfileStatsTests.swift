import Foundation
import CoreKit
import Models
import Networking
import Testing
@testable import SocialFeature

// W1-SOCIAL-CONTRACT stage 1 — the Profile tab's figures come from the routes
// that own them (CR1-contract-decode-exhaustive-07, CR1-thin-feature-correctness-01),
// unknown is never drawn as 0 (CR1-ungated-branch-review-04), and each lane
// loads independently (CR1-thin-feature-correctness-14).
//
// Every test drives the PRODUCTION path: `ProfileModel` over
// `LiveSocialRepository` over `MockAPIClient`, which decodes the bodies below
// with the app's own decoder. Each body is copied from the deployed route
// source (backend `ef6f6a7ee`); the file and lines are quoted on each fixture.

// MARK: - Deployed fixtures

private enum DeployedBody {
    /// `GET /book/me/profile`: `buildProfileResponse`, `me/profile/route.ts:272-293`;
    /// `identity` from `_lib/identity.ts:44-56` (`source:"profile"`). No figure.
    static let profile = #"""
    {"profile":{"displayName":"Reader Will"},"identity":{"sub":"user-123","email":null,"emailVerified":false,"displayName":"Reader Will","authDisplayName":null,"profileDisplayName":"Reader Will","givenName":null,"familyName":null,"preferredUsername":null,"source":"profile"},"inferredLocation":null,"updatedAt":"2026-07-09T10:00:00Z"}
    """#

    /// `GET /book/me/streak`: `me/streak/route.ts:29-43`, `currentStreak` 5,
    /// plus the two keys W1-BE-PROFILE-PREFS adds (`consistencyLast30`,
    /// `consistencyTimezone`), which the decoder must ignore.
    static let streak = #"""
    {"currentStreak":5,"longestStreak":9,"lastActiveDate":"2026-09-26","shieldsHeld":1,"consistencyScore":40,"nextMilestone":{"days":7,"ip":50,"daysRemaining":2},"milestonesReached":[3],"consistencyLast30":null,"consistencyTimezone":"UTC"}
    """#

    /// `GET /book/me/progress`: `me/progress/route.ts:40-53`, `summary` from
    /// `summarizeProgress`, `_lib/progress-repo.ts:458-476`.
    static let progress = #"""
    {"summary":{"booksStarted":3,"booksCompleted":1,"chaptersCompleted":14,"averageBestScore":82,"plan":"FREE","freeBookSlots":2,"unlockedBooksCount":1},"books":[]}
    """#

    /// `GET /book/me/flow-points`: `me/flow-points/route.ts:83-133`.
    static let flowPoints = #"""
    {"summary":{"balance":120,"lifetimeEarned":300,"lifetimeSpent":180,"rewardReadyCount":0,"nextReward":null},"rewards":[],"recentTransactions":[],"referral":{"code":"REF1","path":"/ref/REF1","pendingInvites":0,"activatedInvites":0,"proInvites":0,"activationPointsEarned":0,"proPointsEarned":0},"waysToEarn":[]}
    """#

    /// `GET /book/me/tier`: `me/tier/route.ts:23-34`, fields from
    /// `computeTierProgress`, `_lib/tier-repo.ts:394-420`.
    static func tier(_ currentTier: String) -> String {
        #"{"currentTier":"\#(currentTier)","currentTierDisplay":"Analyst","loopsCompleted":12,"avgQuizScore":78,"categoriesExplored":3,"nextTier":null,"tiers":[]}"#
    }

    /// `GET /book/me/badges`: `me/badges/route.ts:29-35`, each award from
    /// `listBadgeAwards`, `_lib/book-metrics-repo.ts:161-186`. Two awards.
    static let badges = #"""
    {"awards":[{"userId":"user-123","badgeId":"first-chapter","earnedAt":"2026-09-01T00:00:00.000Z","updatedAt":"2026-09-01T00:00:00.000Z","tier":"bronze"},{"userId":"user-123","badgeId":"first-book","earnedAt":"2026-09-02T00:00:00.000Z","updatedAt":"2026-09-02T00:00:00.000Z","tier":"silver"}]}
    """#
}

private enum Route {
    static let profile = "/book/me/profile"
    static let streak = "/book/me/streak"
    static let progress = "/book/me/progress"
    static let flowPoints = "/book/me/flow-points"
    static let tier = "/book/me/tier"
    static let badges = "/book/me/badges"
}

private let unavailable = MockAPIClient.Stub.failure(
    .server(code: "service_unavailable", message: "The service is unavailable.", requestId: "req-1")
)

private func body(_ json: String) -> MockAPIClient.Stub { .success(Data(json.utf8)) }

private func testNamespace() -> String {
    let digest = UUID().uuidString.lowercased().filter { $0.isHexDigit }
    let padded = (digest + String(repeating: "b", count: 64)).prefix(64)
    return "account-v1-\(padded)"
}

/// A mock serving every deployed body, with `overrides` replacing single routes.
private func deployedClient(_ overrides: [String: MockAPIClient.Stub] = [:]) async -> MockAPIClient {
    let client = MockAPIClient()
    let routes: [String: MockAPIClient.Stub] = [
        Route.profile: body(DeployedBody.profile),
        Route.streak: body(DeployedBody.streak),
        Route.progress: body(DeployedBody.progress),
        Route.flowPoints: body(DeployedBody.flowPoints),
        Route.tier: body(DeployedBody.tier("analyst")),
        Route.badges: body(DeployedBody.badges),
    ].merging(overrides) { _, override in override }
    for (path, stub) in routes {
        await client.setStub(stub, for: path)
    }
    return client
}

@MainActor
private func loadedModel(
    _ overrides: [String: MockAPIClient.Stub] = [:]
) async throws -> (ProfileModel, MockAPIClient) {
    let client = await deployedClient(overrides)
    let repository = try LiveSocialRepository(client: client, storageNamespace: testNamespace())
    let model = ProfileModel(repository: repository)
    await model.load()
    return (model, client)
}

/// What the streak, books and points cards state for `stats`, in that order.
@MainActor
private func tiles(_ stats: ProfileStats) -> [ProfileStatItemView.Content] {
    ProfileView.statTiles(for: stats).map(\.statedContent)
}

// MARK: - Figures from their own routes (B–F)

@MainActor
@Suite("Profile figures come from their own routes")
struct ProfileStatsTests {

    /// Target B. `currentStreak` of `GET /book/me/streak` fills the streak card.
    @Test("the streak card states the streak route's currentStreak")
    func streakTileShowsServerCurrentStreak() async throws {
        let (model, client) = try await loadedModel()

        #expect(model.stats.currentStreak == 5)
        let streak = try #require(tiles(model.stats).first)
        #expect(streak.valueText == "5")
        #expect(streak.spokenLabel(for: "Streak") == "5 Streak")
        let paths = await client.recordedEndpoints.map(\.path)
        #expect(paths.contains(Route.streak))
    }

    /// Target C. `summary.booksCompleted` of `GET /book/me/progress`.
    @Test("the books card states the progress summary's booksCompleted")
    func booksTileShowsProgressSummaryBooksCompleted() async throws {
        let (model, _) = try await loadedModel()

        #expect(model.stats.booksFinished == 1)
        #expect(tiles(model.stats)[1].valueText == "1")
    }

    /// Target D. `summary.balance` of `GET /book/me/flow-points`, not the
    /// top-level `balance` `Models.FlowPointsResponse` expects (the route sends
    /// none, so reading it would be unknown or invented).
    @Test("the points card states the flow-points summary's balance, and only that")
    func pointsTileShowsFlowPointsSummaryBalance() async throws {
        let (model, _) = try await loadedModel()
        #expect(model.stats.flowPoints == 120)
        let points = tiles(model.stats)[2]
        let expected: String = 120.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
        #expect(points.valueText == expected)
        #expect(points.isKnown)

        let (topLevelOnly, _) = try await loadedModel([Route.flowPoints: body(#"{"balance":999}"#)])
        #expect(topLevelOnly.stats.flowPoints == nil)
        #expect(tiles(topLevelOnly.stats)[2].isKnown == false)
    }

    /// Target E. The tier comes from `GET /book/me/tier` (issued by
    /// `Endpoints.postTier()`); a badge is drawn only for a recognised tier
    /// the server sent, never "Reader" for an absent or unknown one.
    @Test("the tier badge comes from the tier route and is hidden when the tier is unknown")
    func tierBadgeComesFromTierRouteAndIsHiddenWhenUnknown() async throws {
        let (analyst, client) = try await loadedModel()
        #expect(analyst.stats.tier == .analyst)
        #expect(ProfileView.badgeTier(analyst.stats.tier)?.displayLabel == "Analyst")
        let tierRequest = await client.recordedEndpoints.first { $0.path == Route.tier }
        #expect(tierRequest?.method == .get)

        let (mystery, _) = try await loadedModel([Route.tier: body(DeployedBody.tier("mystery"))])
        #expect(mystery.stats.tier == .unknown("mystery"))
        #expect(ProfileView.badgeTier(mystery.stats.tier) == nil)

        let (absent, _) = try await loadedModel([Route.tier: body(#"{"loopsCompleted":12,"tiers":[]}"#)])
        #expect(absent.stats.tier == nil)
        #expect(ProfileView.badgeTier(absent.stats.tier) == nil)

        let (failed, _) = try await loadedModel([Route.tier: unavailable])
        #expect(failed.stats.tier == nil)
        #expect(ProfileView.badgeTier(failed.stats.tier) == nil)

        // Every tier the server defines is recognised (`tier-repo.ts:27-75`).
        for name in ["reader", "analyst", "synthesizer", "polymath", "luminary"] {
            #expect(ProfileView.badgeTier(ProfileTier(rawValue: name)) != nil, "\(name)")
        }
    }

    /// Target F. The badge count is the number of entries in `awards`.
    @Test("the badge count is the number of awards the badges route returns")
    func badgeCountComesFromAwards() async throws {
        let (model, _) = try await loadedModel()
        #expect(model.stats.badgeCount == 2)
        #expect(model.badges.map(\.badgeId) == ["first-chapter", "first-book"])

        let (none, _) = try await loadedModel([Route.badges: body(#"{"awards":[]}"#)])
        #expect(none.stats.badgeCount == 0, "an empty awards list is a real zero")

        let (noAwards, _) = try await loadedModel([Route.badges: body(#"{"badges":[]}"#)])
        #expect(noAwards.stats.badgeCount == nil, "a body without awards states no count")
    }

    /// Target G. Unknown is not zero: before any route answers, after a route
    /// failed, and when a route answered without an integer, the card draws the
    /// placeholder and VoiceOver hears that the value is not available. Only a
    /// 0 the server sent is drawn as 0.
    @Test("a stat card draws the unknown placeholder while loading or after a failure")
    func statTileRendersUnknownPlaceholderWhileLoadingOrFailed() async throws {
        // Before load: nothing has answered.
        let client = await deployedClient()
        let idle = ProfileModel(repository: try LiveSocialRepository(client: client, storageNamespace: testNamespace()))
        #expect(idle.stats == ProfileStats())
        for (tile, label) in zip(tiles(idle.stats), ["Streak", "Books", "Points"]) {
            #expect(tile.isKnown == false)
            #expect(tile.valueText == "—")
            #expect(tile.valueText != "0")
            #expect(tile.spokenLabel(for: label) == "\(label): not available")
        }

        // Every figure route failed; the profile itself loaded.
        let (failed, _) = try await loadedModel([
            Route.streak: unavailable, Route.progress: unavailable, Route.flowPoints: unavailable,
        ])
        #expect(failed.phase == .loaded)
        #expect(failed.stats.currentStreak == nil)
        #expect(failed.stats.booksFinished == nil)
        #expect(failed.stats.flowPoints == nil)
        #expect(tiles(failed.stats).allSatisfy { $0.valueText == "—" && !$0.isKnown })

        // Answered, but not with an integer: still unknown (a decoder that
        // defaults a missing figure, like `Models.StreakState`, says 0 here).
        let (malformed, _) = try await loadedModel([
            Route.streak: body(#"{"longestStreak":9,"lastActiveDate":null}"#),
            Route.progress: body(#"{"summary":{"booksCompleted":"1"},"books":[]}"#),
            Route.flowPoints: body(#"{"summary":null}"#),
        ])
        #expect(malformed.stats.currentStreak == nil)
        #expect(malformed.stats.booksFinished == nil)
        #expect(malformed.stats.flowPoints == nil)

        // A zero the server sent is stated as zero.
        let (zero, _) = try await loadedModel([Route.streak: body(#"{"currentStreak":0}"#)])
        #expect(zero.stats.currentStreak == 0)
        let zeroTile = try #require(tiles(zero.stats).first)
        #expect(zeroTile.valueText == "0")
        #expect(zeroTile.spokenLabel(for: "Streak") == "0 Streak")
    }
}

// MARK: - Independent lanes (Q)

@MainActor
@Suite("Profile lanes load independently")
struct ProfileLaneIndependenceTests {

    /// Target Q. A badges failure leaves the header and every other figure on
    /// screen, and says so without blocking.
    @Test("a badges failure leaves the profile loaded")
    func badgesFailureLeavesProfileLoaded() async throws {
        let (model, _) = try await loadedModel([Route.badges: unavailable])

        #expect(model.phase == .loaded)
        #expect(model.profile?.displayName == "Reader Will")
        #expect(model.stats.currentStreak == 5)
        #expect(model.stats.booksFinished == 1)
        #expect(model.stats.flowPoints == 120)
        #expect(model.stats.tier == .analyst)
        #expect(model.stats.badgeCount == nil)
        #expect(model.badges.isEmpty)
        #expect(model.loadNotice == "The service is unavailable.")
    }

    /// Target Q. A refresh that fails keeps everything already loaded and
    /// shows a non-blocking notice; the full-screen error is only for a
    /// profile that never loaded.
    @Test("a profile refresh failure keeps the loaded content")
    func profileRefreshFailureKeepsLoadedContent() async throws {
        let (model, client) = try await loadedModel()
        #expect(model.phase == .loaded)
        #expect(model.loadNotice == nil)

        await client.setStub(unavailable, for: Route.profile)
        await client.setStub(unavailable, for: Route.streak)
        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.profile?.userId == "user-123")
        #expect(model.profile?.displayName == "Reader Will")
        #expect(model.stats.currentStreak == 5, "a figure already stated stays stated")
        #expect(model.stats.badgeCount == 2)
        #expect(model.loadNotice == "The service is unavailable.")

        // A later refresh that succeeds clears the notice.
        await client.setStub(body(DeployedBody.profile), for: Route.profile)
        await client.setStub(body(DeployedBody.streak), for: Route.streak)
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.loadNotice == nil)
    }

    /// The one case that IS a full-screen error: the profile failed and
    /// nothing loaded before. The figure lanes that did answer are kept.
    @Test("a profile that never loaded is the only full-screen error")
    func firstLoadProfileFailureIsTheFullScreenError() async throws {
        let (model, _) = try await loadedModel([Route.profile: unavailable])

        #expect(model.phase == .error("The service is unavailable."))
        #expect(model.profile == nil)
        #expect(model.loadNotice == nil)
        #expect(model.stats.currentStreak == 5)
    }
}
