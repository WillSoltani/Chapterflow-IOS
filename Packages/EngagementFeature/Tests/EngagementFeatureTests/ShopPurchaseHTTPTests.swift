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

    @Test("a 2xx whose body does not decode is a purchase with details unavailable, never 'Not Purchased'")
    func undecodable2xxIsAPurchaseWithDetailsUnavailable() async {
        // The route answered 200 (`me/shop/route.ts:216-220`): the points are spent.
        let repo = ShopRouteURLProtocol.repository(status: 200, body: Data(#"{"unexpected":true}"#.utf8))
        do {
            _ = try await repo.purchaseShopItem(itemId: "obsidian")
            Issue.record("an undecodable body must not decode")
        } catch let error as AppError {
            let outcome = ShopPurchaseOutcome.classify(error)
            #expect(outcome == .purchasedDetailsUnavailable)
            #expect(isConfirmedPurchase(outcome))
            #expect(outcome.title.key == "Purchased")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("a dropped connection is 'not confirmed', never 'Not Purchased'")
    func droppedConnectionIsNotConfirmed() async {
        // The POST may have reached the server before the connection dropped.
        let repo = ShopRouteURLProtocol.repository(failure: .networkConnectionLost)
        do {
            _ = try await repo.purchaseShopItem(itemId: "obsidian")
            Issue.record("a dropped connection must not be a purchase")
        } catch let error as AppError {
            let outcome = ShopPurchaseOutcome.classify(error)
            #expect(outcome == .notConfirmed)
            #expect(!isConfirmedPurchase(outcome))
            #expect(outcome.title.key == "Purchase Not Confirmed")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("each outcome has its own honest alert title")
    func alertTitlePerOutcome() {
        #expect(ShopPurchaseOutcome.purchased(itemId: "obsidian", balance: 0).title.key == "Purchased")
        #expect(ShopPurchaseOutcome.notConfirmed.title.key == "Purchase Not Confirmed")
        for refused: ShopPurchaseOutcome in [.alreadyOwned, .tierRequired(message: nil), .insufficientPoints, .invalidItem, .failed(message: "x")] {
            #expect(refused.title.key == "Not Purchased", "\(refused)")
        }
    }

    @Test("an unexpected code is a plain failure and never a purchase; offline is not confirmed")
    func otherErrorsAreHonest() {
        #expect(ShopPurchaseOutcome.classify(.server(code: "server_error", message: "x", requestId: nil)) == .failed(message: "x"))
        #expect(ShopPurchaseOutcome.classify(.offline) == .notConfirmed)
        #expect(isConfirmedPurchase(ShopPurchaseOutcome.classify(.rateLimited(retryAfter: nil))) == false)
        #expect(!ShopPurchaseOutcome.notConfirmed.message.lowercased().contains("purchased."))
    }
}

/// Serves `POST /book/me/shop` through a real `APIClient`, one answer per
/// unique host so parallel tests never share an answer.
final class ShopRouteURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Answer { let status: Int; let body: Data; var failure: URLError.Code? }
    private static let answers = OSAllocatedUnfairLock(initialState: [String: Answer]())

    static func repository(status: Int, body: Data) -> EngagementRepository {
        repository(answer: Answer(status: status, body: body))
    }

    /// The request fails in transport (e.g. the connection drops mid-request).
    static func repository(failure: URLError.Code) -> EngagementRepository {
        repository(answer: Answer(status: 0, body: Data(), failure: failure))
    }

    private static func repository(answer: Answer) -> EngagementRepository {
        let host = "shop-\(UUID().uuidString.lowercased()).chapterflow.test"
        answers.withLock { $0[host] = answer }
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
        if let failure = served.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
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

/// The two outcomes the server answered 2xx to. Replaces the production
/// `ShopPurchaseOutcome.isPurchased`, which nothing in the app called (V2-22).
private func isConfirmedPurchase(_ outcome: ShopPurchaseOutcome) -> Bool {
    switch outcome {
    case .purchased, .purchasedDetailsUnavailable: return true
    default: return false
    }
}
