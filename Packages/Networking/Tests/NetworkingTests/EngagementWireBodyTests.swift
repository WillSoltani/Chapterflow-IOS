import Foundation
import Testing
@testable import Networking

// W2-SURFACES — the engagement write bodies must be exactly what the DEPLOYED
// routes read (backend ef6f6a7ee):
//  - app/app/api/book/me/shop/route.ts:97-107 — POST reads ONLY body.itemId
//    (requireString, maxLength 100); 200 → {itemId, balance, message} (:216-220).
//  - app/app/api/book/me/flow-points/redeem/route.ts:51-54 — POST reads ONLY
//    body.rewardId (requireString 3–64). There is no `action` and no equip route.

private func bodyObject(_ endpoint: Endpoint) throws -> [String: Any] {
    let data = try #require(endpoint.httpBody)
    let object = try JSONSerialization.jsonObject(with: data)
    return try #require(object as? [String: Any])
}

@Suite("Engagement wire bodies (ef6f6a7ee)")
struct EngagementWireBodyTests {

    @Test("a cosmetic purchase is POST /book/me/shop with body exactly {itemId}")
    func cosmeticPurchasePostsItemIdToShop() throws {
        let endpoint = try Endpoints.purchaseShopItem(itemId: "obsidian")
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/shop")
        #expect(endpoint.requiresAuth)
        let body = try bodyObject(endpoint)
        #expect(Set(body.keys) == ["itemId"])
        #expect(body["itemId"] as? String == "obsidian")
    }

    @Test("a reward redeem sends exactly {rewardId}: no itemId, no action")
    func rewardRedeemSendsOnlyRewardId() throws {
        let endpoint = try Endpoints.redeemFlowPoints(rewardId: "bonus_book_unlock")
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/flow-points/redeem")
        let body = try bodyObject(endpoint)
        #expect(Set(body.keys) == ["rewardId"])
        #expect(body["rewardId"] as? String == "bonus_book_unlock")
        #expect(body["action"] == nil)
        #expect(body["itemId"] == nil)
    }
}
