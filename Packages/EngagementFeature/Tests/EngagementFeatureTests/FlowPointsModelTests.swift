import Testing
import Foundation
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
        #expect(model.purchaseOutcome?.isPurchased == false)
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

    @Test("fetchFlowPoints maps the deployed summary.balance, ledger and rewards")
    func fetchFlowPointsDeployed() async throws {
        let repo = EngagementRepository(apiClient: economyClient(balance: 140))
        let resp = try await repo.fetchFlowPoints()
        #expect(resp.balance == 140)
        #expect(resp.ledger?.count == 1)
        #expect(resp.rewards?.first?.status == .locked)
    }

    @Test("a reward redeem sends exactly {rewardId} and drops the cached balance")
    func redeemRewardSendsRewardId() async throws {
        let client = economyClient(balance: 1_000)
        let repo = EngagementRepository(apiClient: client)
        _ = try await repo.fetchFlowPoints()
        let resp = try await repo.redeemReward(rewardId: "bonus_book_unlock")
        #expect(resp.balance == 0)
        let post = try #require(client.recorded.first { $0.method == .post })
        #expect(post.path == "/book/me/flow-points/redeem")
        let body = try #require(post.httpBody)
        #expect(try JSONSerialization.jsonObject(with: body) as? [String: String] == ["rewardId": "bonus_book_unlock"])
        _ = try await repo.fetchFlowPoints()
        #expect(client.recorded.filter { $0.path == "/book/me/flow-points" }.count == 2)
    }

    @Test("a purchase drops the cached shop and balance so the next read asks the server")
    func purchaseInvalidatesCaches() async throws {
        let client = economyClient()
        let repo = EngagementRepository(apiClient: client)
        _ = try await repo.fetchShop()
        _ = try await repo.fetchFlowPoints()
        _ = try await repo.purchaseShopItem(itemId: "obsidian")
        _ = try await repo.fetchShop()
        _ = try await repo.fetchFlowPoints()
        #expect(client.recorded.filter { $0.method == .get && $0.path == "/book/me/shop" }.count == 2)
        #expect(client.recorded.filter { $0.path == "/book/me/flow-points" }.count == 2)
    }
}
