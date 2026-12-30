import Testing
import Foundation
import os
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// MARK: - Helpers

private final class StubClient: APIClientProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    private let lock = NSLock()
    private var sent: [Endpoint] = []
    init(handler: @escaping Handler) { self.handler = handler }
    var recorded: [Endpoint] { lock.lock(); defer { lock.unlock() }; return sent }
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        lock.withLock { sent.append(endpoint) }
        let data = try await handler(endpoint)
        return try JSONCoding.decoder.decode(T.self, from: data)
    }
}

/// `GET /book/me/flow-points` — `me/flow-points/route.ts:86-133`.
private func deployedFlowPointsBody(balance: Int, rewardStatus: String = "locked") -> Data {
    Data(#"""
    {"summary":{"balance":\#(balance),"lifetimeEarned":420,"lifetimeSpent":280,"rewardReadyCount":0,"nextReward":null},
     "rewards":[{"rewardId":"bonus_book_unlock","name":"Bonus Book Unlock","costPoints":900,"type":"book_slot",
                 "status":"\#(rewardStatus)","pointsRemaining":760,"claimedAt":null,"unavailableReason":null}],
     "recentTransactions":[{"transactionId":"t1","direction":"earn","amount":15,"sourceType":"quiz_pass","rewardId":null,
                            "title":"Quiz passed","subtitle":"Chapter 3","createdAt":"2026-07-09T10:00:00Z"}],
     "referral":{"code":"REF-X","path":"/ref/REF-X","pendingInvites":0,"activatedInvites":0,"proInvites":0,
                 "activationPointsEarned":0,"proPointsEarned":0},
     "waysToEarn":[]}
    """#.utf8)
}

/// `GET /book/me/shop` — `me/shop/route.ts:57-94`, gift block included.
private func deployedShopBody(balance: Int) -> Data {
    Data(#"""
    {"items":[{"id":"obsidian","name":"Obsidian","description":"Pure black tones.","type":"theme","ipCost":400,
               "tierGate":null,"meetsTierGate":true,"affordable":\#(balance >= 400)},
              {"id":"frame-analyst","name":"Analyst Frame","description":"A frame.","type":"frame","ipCost":150,
               "tierGate":"analyst","meetsTierGate":false,"affordable":\#(balance >= 150)},
              {"id":"aurora","name":"Aurora","description":"Future type.","type":"hologram","ipCost":50,
               "tierGate":null,"meetsTierGate":true,"affordable":true}],
     "giftAFriend":{"id":"gift_friend_pro_week","name":"Gift a Friend 1 Week Pro","description":"…","ipCost":800,
                    "repeatable":true,"availableToAll":true,"affordable":false},
     "balance":\#(balance),"currentTier":"reader"}
    """#.utf8)
}

private func economyClient(balance: Int = 500, purchase: @escaping @Sendable () throws -> Data = {
    Data(#"{"itemId":"obsidian","balance":100,"message":"Obsidian acquired! You can equip it from your profile settings."}"#.utf8)
}) -> StubClient {
    StubClient { endpoint in
        switch (endpoint.method, endpoint.path) {
        case (.get, "/book/me/flow-points"): return deployedFlowPointsBody(balance: balance)
        case (.get, "/book/me/shop"): return deployedShopBody(balance: balance)
        case (.post, "/book/me/shop"): return try purchase()
        case (.post, "/book/me/flow-points/redeem"):
            return Data(#"{"ok":true,"rewardId":"bonus_book_unlock","balance":0,"message":"Bonus book unlock added."}"#.utf8)
        default: throw AppError.notFound
        }
    }
}

private func item(_ id: String = "obsidian", cost: Int = 400, gate: TierKey? = nil, meets: Bool? = true) -> ShopItem {
    ShopItem(id: id, kind: .theme, name: "Item", description: "", ipCost: cost, tierGate: gate, meetsTierGate: meets)
}

// MARK: - FlowPointsModel

@Suite("FlowPointsModel")
@MainActor
struct FlowPointsModelTests {

    @Test("load transitions to .loaded with the server's balance and ledger")
    func loadTransitionsToLoaded() async {
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: economyClient(balance: 750)))
        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }
        guard case .loaded(let balance, let ledger) = model.loadState else {
            Issue.record("Expected .loaded state after fetch")
            return
        }
        #expect(balance == 750)
        #expect(model.balance == 750)
        #expect(ledger.count == 1)
    }

    /// The model lives as long as the session, so opening the screen again after
    /// a passed quiz used to show the balance from before the quiz.
    @Test("opening the screen again asks the server again and keeps the old balance until it answers")
    func reopeningReadsTheBalanceAgain() async {
        let answers = OSAllocatedUnfairLock(initialState: 0)
        let client = StubClient { endpoint in
            guard endpoint.path == "/book/me/flow-points" else { throw AppError.notFound }
            let count = answers.withLock { $0 += 1; return $0 }
            return deployedFlowPointsBody(balance: count == 1 ? 100 : 240)
        }
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: client))
        model.load()
        await waitUntil { model.balance == 100 }
        #expect(model.balance == 100)

        model.load()
        guard case .loaded = model.loadState else {
            Issue.record("The balance on screen was replaced by a loading state")
            return
        }
        await waitUntil { model.balance == 240 }
        #expect(model.balance == 240)
        #expect(client.recorded.count == 2)
    }

    /// Red-team L (CL-111, invariant 16): the balance used to read 0 before load.
    @Test("the balance is unknown before the first load, and affordability is never computed from it")
    func flowPointsBalanceIsUnknownBeforeFirstLoad() {
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: economyClient()))
        #expect(model.balance == nil)
        #expect(model.balanceText == "—")
        #expect(model.action(for: item(cost: 0)) == .balanceUnknown)
        #expect(model.action(for: item(cost: 400)) == .balanceUnknown)
    }

    @Test("a failed first load leaves the balance unknown, never 0")
    func failedLoadLeavesBalanceUnknown() async {
        let client = StubClient { _ in throw AppError.server(code: "server_error", message: "", requestId: nil) }
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: client))
        model.load()
        await waitUntil { if case .error = model.loadState { return true } else { return false } }
        #expect(model.balance == nil)
        #expect(model.balanceText == "—")
    }

    @Test("actions come from server facts: buy, cannot afford, needs tier")
    func actionsFromServerFacts() async {
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: economyClient(balance: 300)))
        await model.refresh()
        #expect(model.action(for: item(cost: 300)) == .buy)
        #expect(model.action(for: item(cost: 301)) == .cannotAfford)
        #expect(model.action(for: item(cost: 10, gate: .analyst, meets: false)) == .needsTier(.analyst))
    }

    @Test("every deployed shop item is listed, an unknown type included; the gift is not")
    func everyShopItemListed() async {
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: economyClient()))
        model.loadShopIfNeeded()
        await waitUntil { if case .loaded = model.shopLoadState { return true } else { return false } }
        #expect(model.shopItems.map(\.id) == ["obsidian", "frame-analyst", "aurora"])
        #expect(model.shopItems[2].kind == .unknown("hologram"))
        #expect(!model.shopItems.contains { $0.id == "gift_friend_pro_week" })
        #expect(model.balance == 500, "the shop body states the balance too")
    }

    @Test("a confirmed purchase posts exactly {itemId} and shows the server's balance only after it answers")
    func confirmedPurchaseAdoptsServerBalance() async throws {
        let client = economyClient(balance: 500)
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: client))
        await model.refresh()
        #expect(model.balance == 500)
        await model.purchase(item())
        #expect(model.purchaseOutcome == .purchased(itemId: "obsidian", balance: 100))
        // The refetch after the purchase re-reads the stub (500): that later
        // server answer wins over the purchase answer, as it should.
        let post = try #require(client.recorded.first { $0.method == .post })
        #expect(post.path == "/book/me/shop")
        let body = try #require(post.httpBody)
        #expect(try JSONSerialization.jsonObject(with: body) as? [String: String] == ["itemId": "obsidian"])
        #expect(!model.isPurchasing)
    }

    @Test("a refused purchase names the refusal and claims nothing")
    func refusedPurchaseIsHonest() async {
        let client = economyClient(balance: 500) {
            throw AppError.server(code: "already_owned", message: "You already own this item.", requestId: nil)
        }
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: client))
        await model.refresh()
        await model.purchase(item())
        #expect(model.purchaseOutcome == .alreadyOwned)
        // Not one of the two confirmed-purchase outcomes (V2-22: `isPurchased` removed).
        switch model.purchaseOutcome {
        case .purchased?, .purchasedDetailsUnavailable?: Issue.record("a refused purchase reads as purchased")
        default: break
        }
        #expect(model.balance == 500)
    }

    /// Reviewer r2: the outcome alert is presented as soon as `purchaseOutcome`
    /// is set, BEFORE the post-purchase refetch runs, and offline that refetch
    /// cannot reach the server at all. So the alert may not say the balance
    /// "has been refreshed".
    @Test("an offline purchase is not confirmed and never claims the balance was refreshed")
    func offlinePurchaseClaimsNoRefresh() async {
        let offline = FlagBox()
        let client = StubClient { endpoint in
            if offline.isOn { throw AppError.offline }
            switch (endpoint.method, endpoint.path) {
            case (.get, "/book/me/flow-points"): return deployedFlowPointsBody(balance: 500)
            case (.get, "/book/me/shop"): return deployedShopBody(balance: 500)
            default: throw AppError.notFound
            }
        }
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: client))
        await model.refresh()
        #expect(model.balance == 500)
        offline.isOn = true
        await model.purchase(item())
        #expect(model.purchaseOutcome == .notConfirmed)
        let message = model.purchaseOutcome?.message.lowercased() ?? ""
        #expect(!message.isEmpty)
        #expect(!message.contains("refreshed"), "\(message)")
        #expect(model.balance == 500)
    }

    @Test("no purchase outcome claims a refresh, which has not run when its alert appears")
    func noOutcomeClaimsACompletedRefresh() {
        let outcomes: [ShopPurchaseOutcome] = [
            .purchased(itemId: "obsidian", balance: 100), .purchasedDetailsUnavailable, .alreadyOwned,
            .tierRequired(message: nil), .insufficientPoints, .invalidItem, .notConfirmed, .failed(message: "x"),
        ]
        for outcome in outcomes {
            #expect(!outcome.message.lowercased().contains("refreshed"), "\(outcome): \(outcome.message)")
        }
    }

    /// Q1 (DEFERRED): the rewards section is gated off by one policy constant.
    @Test("rewards are not offered while the policy is off, even when the server lists them")
    func rewardsGatedByPolicy() async {
        #expect(FlowPointsModel.rewardsOffered == false)
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: economyClient()))
        await model.refresh()
        #expect(model.rewards.isEmpty)
    }

    @Test("a refresh that fails after a successful load is surfaced; the balance stays")
    func refreshFailureAfterLoadIsSurfaced() async {
        let failing = FlagBox()
        let client = StubClient { _ in
            if failing.isOn { throw AppError.server(code: "server_error", message: "", requestId: nil) }
            return deployedFlowPointsBody(balance: 140)
        }
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: client))
        await model.refresh()
        #expect(model.refreshFailure == nil)
        failing.isOn = true
        await model.refresh()
        #expect(model.refreshFailure != nil)
        #expect(model.balance == 140)
        #expect(EngagementFreshnessNote.text(freshness: model.freshness, refreshFailed: true)?.hasPrefix("Couldn't refresh") == true)
    }

    /// Red-team E: the server has no ownership, equip route or v1 gift/referral.
    /// Scans the FlowPoints sources' string literals (comments excluded).
    @Test("the shop draws no Equip, Owned or Equipped control and no gift or referral surface")
    func shopDrawsNoEquipOwnedOrGiftControls() throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/EngagementFeature/FlowPoints")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(files.count >= 4)
        let forbidden = try NSRegularExpression(
            pattern: #""[^"\n]*(\bEquip|\bOwned\b|Gift|giftAFriend|referral|Referral)[^"\n]*""#
        )
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            let hits = forbidden.matches(in: code, range: NSRange(code.startIndex..., in: code))
                .compactMap { Range($0.range, in: code).map { String(code[$0]) } }
            #expect(hits.isEmpty, "\(file.lastPathComponent) draws \(hits)")
            #expect(!code.contains("isOwned") && !code.contains("isEquipped") && !code.contains(".equip"),
                    "\(file.lastPathComponent) reads an ownership/equip state the server never sends")
        }
        let shopKeys = Mirror(reflecting: ShopResponse(items: [])).children.compactMap(\.label)
        #expect(!shopKeys.contains { $0.lowercased().contains("gift") })
        let pointsKeys = Mirror(reflecting: FlowPointsResponse(balance: 0)).children.compactMap(\.label)
        #expect(!pointsKeys.contains { $0.lowercased().contains("referral") })
    }

    // MARK: - W6-HONEST-SURFACES: one refresh failure per ledger (V2-10), wrapped cancellation (V4-02)

    @Test("a shop refresh failure does not mark the points ledger")
    func shopRefreshFailureDoesNotMarkThePointsLedger() async {
        let shopDown = FlagBox()
        let pointsDown = FlagBox()
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: ledgerClient(pointsDown: pointsDown, shopDown: shopDown)))
        await model.performFetch(forceRefresh: true)
        await model.performShopFetch(forceRefresh: true)
        shopDown.isOn = true
        await model.refresh()
        #expect(model.refreshFailure == nil, "the points ledger refreshed: its tab says nothing failed")
        #expect(model.shopRefreshFailure != nil, "the shop's own failure is kept")
        #expect(model.shopItems.count == 3, "the loaded shop stays")
        // And the other way round: a points failure does not mark the shop.
        shopDown.isOn = false
        pointsDown.isOn = true
        await model.refresh()
        #expect(model.refreshFailure != nil)
        #expect(model.shopRefreshFailure == nil, "the shop refreshed: its tab says nothing failed")
        #expect(model.balance == 500, "the loaded balance stays")
    }

    @Test("a wrapped cancellation of the points load shows no error and keeps the loaded data", arguments: FlowCancelShape.allCases)
    func pointsLoadWrappedCancellation(_ shape: FlowCancelShape) async {
        let cancel = CancelBox()
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: ledgerClient(cancel: cancel)))
        await model.performFetch(forceRefresh: true)
        cancel.error = shape.error
        await model.performFetch(forceRefresh: true)
        #expect(model.refreshFailure == nil, "a cancelled refresh is superseded, not failed: \(shape)")
        #expect(model.balance == 500 && model.ledger.count == 1, "the loaded balance and ledger stay")

        let fresh = FlowPointsModel(repository: EngagementRepository(apiClient: ledgerClient(cancel: CancelBox(shape.error))))
        await fresh.performFetch(forceRefresh: false)
        if case .error(let error) = fresh.loadState { Issue.record("a cancellation rendered as an error: \(error)") }
        #expect(fresh.refreshFailure == nil)
    }

    @Test("a wrapped cancellation of the shop load shows no error and keeps the loaded data", arguments: FlowCancelShape.allCases)
    func shopLoadWrappedCancellation(_ shape: FlowCancelShape) async {
        let cancel = CancelBox()
        let model = FlowPointsModel(repository: EngagementRepository(apiClient: ledgerClient(cancel: cancel)))
        await model.performShopFetch(forceRefresh: true)
        cancel.error = shape.error
        await model.performShopFetch(forceRefresh: true)
        #expect(model.shopRefreshFailure == nil && model.refreshFailure == nil, "a cancelled refresh is superseded, not failed: \(shape)")
        #expect(model.shopItems.count == 3, "the loaded shop stays")

        let fresh = FlowPointsModel(repository: EngagementRepository(apiClient: ledgerClient(cancel: CancelBox(shape.error))))
        await fresh.performShopFetch(forceRefresh: false)
        if case .error(let error) = fresh.shopLoadState { Issue.record("a cancellation rendered as an error: \(error)") }
    }
}

/// The three shapes a cancelled request arrives in (V4-02).
enum FlowCancelShape: String, CaseIterable, Sendable {
    case cancellationError, urlErrorCancelled, bridgedNSError

    var error: any Error {
        switch self {
        case .cancellationError: CancellationError()
        case .urlErrorCancelled: URLError(.cancelled)
        case .bridgedNSError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        }
    }
}

private final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any Error)?
    init(_ error: (any Error)? = nil) { stored = error }
    var error: (any Error)? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// The deployed points and shop answers; each ledger fails or is cancelled on its own.
private func ledgerClient(pointsDown: FlagBox = FlagBox(), shopDown: FlagBox = FlagBox(), cancel: CancelBox = CancelBox()) -> StubClient {
    StubClient { endpoint in
        if let error = cancel.error { throw error }
        switch (endpoint.method, endpoint.path) {
        case (.get, "/book/me/flow-points"):
            if pointsDown.isOn { throw AppError.server(code: "internal", message: "down", requestId: nil) }
            return deployedFlowPointsBody(balance: 500)
        case (.get, "/book/me/shop"):
            if shopDown.isOn { throw AppError.server(code: "internal", message: "down", requestId: nil) }
            return deployedShopBody(balance: 500)
        default: throw AppError.notFound
        }
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

// MARK: - EngagementRepository — Insight Points

@Suite("EngagementRepository — Insight Points")
struct EngagementRepositoryFlowPointsTests {

    @Test("readFlowPoints maps the deployed summary.balance, ledger and rewards")
    func fetchFlowPointsDeployed() async throws {
        let repo = EngagementRepository(apiClient: economyClient(balance: 140))
        let resp = try await repo.readFlowPoints().value
        #expect(resp.balance == 140)
        #expect(resp.ledger?.count == 1)
        #expect(resp.rewards?.first?.status == .locked)
    }

    // V2-07 / OD-34: `EngagementRepository.redeemReward` had no production
    // caller (iOS v1 offers no reward) and was removed with the test that
    // pinned only it. The redeem wire body stays pinned where the factory
    // lives: NetworkingTests `EngagementWireBodyTests` (`Endpoints.redeemFlowPoints`).

    @Test("a purchase drops the cached shop and balance so the next read asks the server")
    func purchaseInvalidatesCaches() async throws {
        let client = economyClient()
        let repo = EngagementRepository(apiClient: client)
        _ = try await repo.readShop().value
        _ = try await repo.readFlowPoints().value
        _ = try await repo.purchaseShopItem(itemId: "obsidian")
        _ = try await repo.readShop().value
        _ = try await repo.readFlowPoints().value
        #expect(client.recorded.filter { $0.method == .get && $0.path == "/book/me/shop" }.count == 2)
        #expect(client.recorded.filter { $0.path == "/book/me/flow-points" }.count == 2)
    }
}
