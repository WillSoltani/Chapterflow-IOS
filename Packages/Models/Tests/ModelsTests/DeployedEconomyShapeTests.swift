import Testing
import Foundation
@testable import Models

// MARK: - Deployed-shape contract tests: the engagement economy (W2-SURFACES)
//
// Split out of DeployedShapeContractTests.swift / EvolutionTests.swift, which
// sit at the 600-line lint ceiling. Fixtures are copied from the DEPLOYED route
// source at backend ef6f6a7ee; provenance is noted per suite.

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder.chapterFlow.decode(T.self, from: Data(json.utf8))
}

// Provenance: app/app/api/book/me/tier/route.ts:16-36.
@Suite("Deployed shape — GET /book/me/tier: unknown is not the top tier")
struct DeployedTierUnknownShapeTests {

    @Test("a body that omits nextTier and the metrics leaves them unknown, never the top tier or 0")
    func absentNextTierIsUnknownNotTopTier() throws {
        // The synthetic registry fixture `tier.post` carries only these keys.
        let state = try decode(TierResponse.self, #"{"currentTier":"READER","overallProgress":0,"tiers":[]}"#).tier
        #expect(state.currentTier == .reader)
        #expect(!state.isTopTier)
        #expect(state.nextTier == nil)
        #expect(state.loopsCompleted == nil)
        #expect(state.avgQuizScore == nil)
        #expect(state.categoriesExplored == nil)
    }
}

// Provenance: app/app/api/book/me/shop/route.ts:57-94 (GET).
@Suite("Deployed shape — GET /book/me/shop")
struct DeployedShopShapeTests {

    static let body = #"""
    {"items":[{"id":"obsidian","name":"Obsidian","description":"Pure black tones with subtle geometric patterns.","type":"theme",
               "ipCost":400,"tierGate":null,"meetsTierGate":true,"affordable":false},
              {"id":"frame-analyst","name":"Analyst Frame","description":"A frame.","type":"frame","ipCost":150,
               "tierGate":"analyst","meetsTierGate":false,"affordable":false},
              {"id":"winter","name":"Winter","description":"Seasonal.","type":"seasonal","ipCost":300,
               "tierGate":null,"meetsTierGate":true,"affordable":true}],
     "giftAFriend":{"id":"gift_friend_pro_week","name":"Gift a Friend 1 Week Pro","description":"Give a friend a free week of Pro access.",
                    "ipCost":800,"repeatable":true,"availableToAll":true,"affordable":false},
     "balance":140,"currentTier":"reader"}
    """#

    @Test("every deployed item decodes with type, ipCost and the tier gate; none is dropped")
    func deployedShopItemsDecodeTypeAndIpCostNoneDropped() throws {
        let shop = try decode(ShopResponse.self, Self.body)
        #expect(shop.items.count == 3)
        #expect(shop.items.map(\.id) == ["obsidian", "frame-analyst", "winter"])
        #expect(shop.items.map(\.kind) == [.theme, .frame, .seasonal])
        #expect(shop.items.map(\.ipCost) == [400, 150, 300])
        #expect(shop.items[0].tierGate == nil)
        #expect(shop.items[1].tierGate == .analyst)
        #expect(shop.items[1].meetsTierGate == false)
        #expect(shop.items[2].affordable == true)
        #expect(shop.balance == 140)
        #expect(shop.currentTier == .reader)
    }
}

// Provenance: app/app/api/book/me/shop/route.ts:216-220 (POST, cosmetic) and
// me/flow-points/redeem/route.ts:123-128.
@Suite("Deployed shape — shop purchase and reward redeem responses")
struct DeployedEconomyWriteShapeTests {

    @Test("a cosmetic purchase answer decodes its itemId and the server balance")
    func purchaseResponseDecodes() throws {
        let response = try decode(ShopPurchaseResponse.self, #"""
        {"itemId":"obsidian","balance":0,"message":"Obsidian acquired! You can equip it from your profile settings."}
        """#)
        #expect(response.itemId == "obsidian")
        #expect(response.balance == 0)
    }

    @Test("a reward redeem answer decodes {ok, rewardId, balance, message}")
    func redeemResponseDecodes() throws {
        let response = try decode(RedeemFlowPointsResponse.self, #"""
        {"ok":true,"rewardId":"bonus_book_unlock","balance":0,"message":"Bonus book unlock added."}
        """#)
        #expect(response.rewardId == "bonus_book_unlock")
        #expect(response.balance == 0)
        #expect(response.ok == true)
    }
}

// Provenance: app/app/api/book/me/badges/route.ts:29-36, rows from
// _lib/book-metrics-repo.ts:161-187.
@Suite("Deployed shape — GET /book/me/badges: naming and unknown ≠ empty")
struct DeployedBadgesNamingShapeTests {

    /// CR1-19: the award carries no name. The decoder used to fall back to the
    /// raw id ("first-chapter") as the badge's name.
    @Test("an award with no name is never named by its raw badgeId")
    func earnedAwardIsNeverNamedByRawId() throws {
        let payload = #"""
        {"awards":[{"userId":"u-1","badgeId":"first-chapter","earnedAt":"2026-09-20T10:00:00.000Z","updatedAt":"2026-09-20T10:00:00.000Z","tier":"Bronze"}]}
        """#
        let badge = try #require(try decode(BadgesResponse.self, payload).badges.first)
        #expect(badge.badgeId == "first-chapter")
        #expect(badge.name != badge.badgeId)
        #expect(badge.name == BadgeItem.genericName)
    }

    /// CR1-19: unknown ≠ empty. A body that names no badge list said nothing
    /// about which badges were earned; it used to decode as `[]` ("none").
    @Test("a badges body with neither awards nor badges is a failure, not an empty list")
    func badgesBodyWithoutAwardsIsFailureNotEmpty() {
        #expect(throws: DecodingError.self) {
            _ = try decode(BadgesResponse.self, #"{"error":null}"#)
        }
        #expect(throws: DecodingError.self) {
            _ = try decode(BadgesResponse.self, "{}")
        }
    }
}

// Provenance: app/app/api/book/me/flow-points/route.ts:22-134 and
// me/shop/route.ts:57-94.
@Suite("Deployed shape — Insight Points rewards, balance and items")
struct DeployedInsightPointsShapeTests {

    /// `rewards[]` (`me/flow-points/route.ts:43-66`) carries each reward's own
    /// server `status`; the iOS rewards list must read it from here.
    @Test("rewards[] decodes rewardId, cost and the server status, unknown status kept")
    func rewardsDecode() throws {
        let payload = #"""
        {"summary":{"balance":140,"lifetimeEarned":420,"lifetimeSpent":280,"rewardReadyCount":0,"nextReward":null},
         "rewards":[{"rewardId":"bonus_book_unlock","name":"Bonus Book Unlock","description":"Add one extra free book slot without subscribing.",
                     "costPoints":900,"type":"book_slot","bookSlotDelta":1,"oneTimePerUser":true,"freeOnly":true,"highlight":"…",
                     "status":"locked","pointsRemaining":760,"claimedAt":null,"unavailableReason":null},
                    {"rewardId":"pro_pass_7d","name":"7-Day Pro Pass","costPoints":2400,"type":"pro_pass","status":"claimed",
                     "pointsRemaining":2260,"claimedAt":"2026-09-01T00:00:00.000Z","unavailableReason":null},
                    {"rewardId":"pro_pass_30d","name":"30-Day Pro Pass","costPoints":6500,"type":"pro_pass","status":"future_state",
                     "pointsRemaining":6360,"claimedAt":null,"unavailableReason":null}],
         "recentTransactions":[],"referral":{"code":"REF-X","path":"/ref/REF-X","pendingInvites":0,"activatedInvites":0,
           "proInvites":0,"activationPointsEarned":0,"proPointsEarned":0},"waysToEarn":[]}
        """#
        let response = try decode(FlowPointsResponse.self, payload)
        let rewards = try #require(response.rewards)
        #expect(rewards.map(\.rewardId) == ["bonus_book_unlock", "pro_pass_7d", "pro_pass_30d"])
        #expect(rewards[0].status == .locked)
        #expect(rewards[0].costPoints == 900)
        #expect(rewards[0].pointsRemaining == 760)
        #expect(rewards[1].status == .claimed)
        #expect(rewards[2].status == .unknown("future_state"))
    }

    /// CL-111 / invariant 16: a body that states no balance leaves it unknown.
    /// Defaulting it to 0 would display a balance the server never confirmed.
    @Test("a body with no balance anywhere is a decode failure, never 0")
    func missingBalanceIsFailure() {
        #expect(throws: DecodingError.self) {
            _ = try decode(FlowPointsResponse.self, #"{"rewards":[]}"#)
        }
        #expect(throws: DecodingError.self) {
            _ = try decode(FlowPointsResponse.self, #"{"summary":{"lifetimeEarned":3}}"#)
        }
    }

    @Test("a body without items is a decode failure, not an empty shop")
    func missingItemsIsFailure() {
        #expect(throws: DecodingError.self) {
            _ = try decode(ShopResponse.self, #"{"balance":10}"#)
        }
    }
}
