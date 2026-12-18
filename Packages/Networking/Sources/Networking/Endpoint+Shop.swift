import Foundation

// MARK: - Insight Points shop
//
// The cosmetic purchase lives here, not in `Endpoint.swift`, which sits at the
// 600-line lint ceiling (preamble §9).

extension Endpoints {

    /// `POST /book/me/shop` — buy one cosmetic (theme, frame or seasonal item).
    ///
    /// Body exactly `{"itemId":"obsidian"}` (`me/shop/route.ts:107`) → 200
    /// `{"itemId","balance","message"}` (`:216-220`). Errors are 400s with
    /// `invalid_item` (`:163`), `tier_required` (`:168-174`), `already_owned`
    /// (`:182`) or `insufficient_points` (`_lib/flow-points-repo.ts:1547-1548`).
    /// The route's gift branch (`:114-157`) is never reached from iOS: gift
    /// creation is cut for v1 (OD-11), and no caller passes the gift item id.
    /// There is no equip route anywhere on the server.
    public static func purchaseShopItem(itemId: String) throws -> Endpoint {
        try Endpoint(
            method: .post,
            path: "/book/me/shop",
            body: ShopPurchaseBody(itemId: itemId)
        )
    }
}
