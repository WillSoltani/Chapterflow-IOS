import Testing
import Foundation
import os
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// The cosmetic purchase's refusals, fed as REAL HTTP status + body through the
// production `APIClient` and its error mapping (`ErrorEnvelope.swift`), then
// named by the one helper `ShopPurchaseOutcome.classify`. A change in how the
// client maps a 400 shows up here as a failing test, not as "already owned"
// silently turning into a generic failure.
//
// Route evidence (backend ef6f6a7ee):
//  - me/shop/route.ts:163      400 invalid_item  "Item not found in the shop catalog."
//  - me/shop/route.ts:168-174  400 tier_required "You need to reach analyst tier to purchase this item."
//  - me/shop/route.ts:182      400 already_owned "You already own this item."
//  - _lib/flow-points-repo.ts:1547-1548  400 insufficient_points (TransactionCanceledException)
//  - me/shop/route.ts:216-220  200 {itemId, balance, message}

@Suite("Shop purchase — real HTTP status and body")
struct ShopPurchaseHTTPTests {

    private static func envelope(_ code: String, _ message: String) -> Data {
        Data(#"{"error":{"code":"\#(code)","message":"\#(message)","requestId":"req-1"}}"#.utf8)
    }

    @Test(
        "each refusal code produces its own honest outcome",
        arguments: [
            ("already_owned", "You already own this item.", ShopPurchaseOutcome.alreadyOwned),
            ("tier_required", "You need to reach analyst tier to purchase this item.",
             ShopPurchaseOutcome.tierRequired(message: "You need to reach analyst tier to purchase this item.")),
            ("insufficient_points", "Insufficient Insight Points balance.", ShopPurchaseOutcome.insufficientPoints),
            ("invalid_item", "Item not found in the shop catalog.", ShopPurchaseOutcome.invalidItem),
        ]
    )
    func refusalCodesMapToTheirOutcome(_ code: String, _ message: String, _ expected: ShopPurchaseOutcome) async {
        let repo = ShopRouteURLProtocol.repository(status: 400, body: Self.envelope(code, message))
        do {
            _ = try await repo.purchaseShopItem(itemId: "obsidian")
            Issue.record("HTTP 400 \(code) must not be treated as a purchase")
        } catch let error as AppError {
            #expect(ShopPurchaseOutcome.classify(error) == expected)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("a 200 answer is the purchase, with the server's balance")
    func successAnswerIsThePurchase() async throws {
        let repo = ShopRouteURLProtocol.repository(
            status: 200,
            body: Data(#"{"itemId":"obsidian","balance":0,"message":"Obsidian acquired! You can equip it from your profile settings."}"#.utf8)
        )
        let response = try await repo.purchaseShopItem(itemId: "obsidian")
        #expect(response == ShopPurchaseResponse(
            itemId: "obsidian", balance: 0,
            message: "Obsidian acquired! You can equip it from your profile settings."
        ))
    }

    @Test("an unexpected code is a plain failure and never a purchase; offline is not confirmed")
    func otherErrorsAreHonest() {
        #expect(ShopPurchaseOutcome.classify(.server(code: "server_error", message: "x", requestId: nil)) == .failed(message: "x"))
        #expect(ShopPurchaseOutcome.classify(.offline) == .notConfirmed)
        #expect(ShopPurchaseOutcome.classify(.rateLimited(retryAfter: nil)).isPurchased == false)
        #expect(!ShopPurchaseOutcome.notConfirmed.message.lowercased().contains("purchased."))
    }
}

/// Serves `POST /book/me/shop` through a real `APIClient`, one answer per
/// unique host so parallel tests never share an answer.
final class ShopRouteURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Answer { let status: Int; let body: Data }
    private static let answers = OSAllocatedUnfairLock(initialState: [String: Answer]())

    static func repository(status: Int, body: Data) -> EngagementRepository {
        let host = "shop-\(UUID().uuidString.lowercased()).chapterflow.test"
        answers.withLock { $0[host] = Answer(status: status, body: body) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ShopRouteURLProtocol.self]
        let client = APIClient(
            baseURL: URL(string: "https://\(host)")!,
            tokenProvider: StaticShopToken(),
            session: URLSession(configuration: configuration),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
        return EngagementRepository(apiClient: client)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let answer = Self.answers.withLock { $0[host] } ?? Answer(status: 404, body: Data())
        let served = request.httpMethod == "POST" && url.path.hasSuffix("/book/me/shop")
            ? answer : Answer(status: 404, body: Data())
        let response = HTTPURLResponse(
            url: url, statusCode: served.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: served.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct StaticShopToken: TokenProviding {
    func validToken() async throws -> String? { "shop-seam-token" }
    func refresh() async throws { throw AppError.unauthenticated }
    func stepUp() async throws { throw AppError.unauthenticated }
    func reportSessionError(_ error: AppError) async {}
}
