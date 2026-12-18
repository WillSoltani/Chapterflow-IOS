import Foundation
import Networking

// An endpoint-definition file (`Endpoints+*.swift`): the native contract
// inventory (`scripts/contracts/generate_ios_native_inventory.py`) discovers
// the factories declared here and requires each one to carry a record in
// `contracts/native-ios/v1/ios-native-contract-inventory-source.json`.

// MARK: - The server's due-card TOTAL

extension Endpoints {
    /// `GET /book/me/reviews?mode=stats` → `{ stats: { totalCards, dueCards, avgRetrievability, bookIds } }`.
    ///
    /// Deployed `me/reviews/route.ts:27-31` + `_lib/fsrs-repo.ts:290-317`.
    /// `dueCards` is the TOTAL due count. The due-mode `count` is not: it is
    /// the length of one page, capped at the page size (`route.ts:68-95`).
    static func getReviewStats() -> Endpoint {
        Endpoint(
            method: .get,
            path: "/book/me/reviews",
            query: [URLQueryItem(name: "mode", value: "stats")],
            requiresAuth: true
        )
    }
}
