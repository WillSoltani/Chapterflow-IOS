import Foundation
import Observation
import CoreKit
import Models

// MARK: - FlowPointsModel

/// View model for the Insight Points screen: the balance, the ledger and the
/// cosmetics shop.
///
/// Everything it shows is the server's word: the balance is unknown (`nil`,
/// drawn "—") until the server states it, a purchase is never shown as made
/// before `POST /book/me/shop` answers, and affordability is never computed
/// from an unknown balance. The server has no ownership, equipped state or
/// equip route, so there is no "Owned", "Equipped" or "Equip" state here, and
/// nothing offers a gift (`giftAFriend`) or a referral (OD-11).
@Observable
@MainActor
public final class FlowPointsModel {

    // MARK: - Nested types

    public enum Tab: Hashable {
        case ledger
        case shop
    }

    public enum LoadState {
        case loading
        case loaded(balance: Int, ledger: [FlowLedgerEntry])
        case error(AppError)
    }

    public enum ShopLoadState {
        case idle
        case loading
        case loaded([ShopItem])
        case error(AppError)
    }

    // MARK: - Policy

    /// Q1 (DEFERRED to the owner): whether iOS offers the Insight-Point
    /// rewards that grant entitlements (`bonus_book_unlock`, `pro_pass_7d`,
    /// `pro_pass_30d`). Off until the owner answers (Guideline 3.1.1, OD-11).
    /// The redeem wire (`{rewardId}`) is kept correct and unit-pinned, so
    /// turning this on is the one-line change.
    public static let rewardsOffered = false

    // MARK: - State

    public private(set) var loadState: LoadState = .loading
    public private(set) var shopLoadState: ShopLoadState = .idle
    public var selectedTab: Tab = .ledger
    public private(set) var isRefreshing = false

    /// The server's balance from its latest answer (flow points, shop or a
    /// purchase), or `nil` until one arrives. Never 0 by default.
    public private(set) var balance: Int?
    /// When the server stated ``balance``. An older answer (a cached read that
    /// resolves after a purchase) never replaces a newer one.
    private var balanceStatedAt: Date?
    /// The rewards the server listed, only while ``rewardsOffered`` is on.
    public private(set) var rewards: [FlowPointsReward] = []

    /// How fresh the balance/ledger are, and whether a refresh of the loaded
    /// balance/ledger failed (CL-111). The shop keeps its own (V2-10).
    public private(set) var freshness: EngagementFreshness?
    public private(set) var refreshFailure: AppError?
    public private(set) var shopFreshness: EngagementFreshness?
    /// Set when a refresh of the loaded shop failed; only the Shop tab says so.
    public private(set) var shopRefreshFailure: AppError?

    /// The item waiting for the reader to confirm a purchase.
    public private(set) var pendingItem: ShopItem?
    /// `true` while `POST /book/me/shop` is in flight.
    public private(set) var isPurchasing = false
    /// What the most recent purchase came to; cleared when a new one starts.
    public private(set) var purchaseOutcome: ShopPurchaseOutcome?

    // MARK: - Dependencies

    private let repository: EngagementRepository
    private let loadSlot = TaskSlot()
    private let shopSlot = TaskSlot()

    // MARK: - Init

    public init(repository: EngagementRepository) {
        self.repository = repository
    }

    // MARK: - Intents

    /// Called on view appear and by "Try Again". This model lives as long as the
    /// session, so once loaded it asks the server again (a passed quiz may have
    /// paid points since) and keeps showing the last answer meanwhile.
    public func load() {
        if case .loaded = loadState {
            loadSlot.start { [weak self] in
                await self?.performFetch(forceRefresh: true)
            }
            return
        }
        loadState = .loading
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    /// Loads the shop when the Shop tab is selected, or retries after a failure.
    public func loadShopIfNeeded() {
        switch shopLoadState {
        case .loaded, .loading: return
        case .idle, .error: break
        }
        shopLoadState = .loading
        shopSlot.start { [weak self] in
            await self?.performShopFetch(forceRefresh: false)
        }
    }

    /// Pull-to-refresh: re-fetches the balance/ledger and, once opened, the shop.
    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        if case .idle = shopLoadState {
            await performFetch(forceRefresh: true)
            return
        }
        async let points: Void = performFetch(forceRefresh: true)
        async let shop: Void = performShopFetch(forceRefresh: true)
        _ = await (points, shop)
    }

    /// Presents the purchase confirmation for `item`.
    public func showConfirmation(for item: ShopItem) {
        purchaseOutcome = nil
        pendingItem = item
    }

    public func dismissConfirmation() {
        pendingItem = nil
    }

    public func dismissOutcome() {
        purchaseOutcome = nil
    }

    /// Buys the pending item. The outcome is shown only once the server answers.
    public func confirm() {
        guard let item = pendingItem, !isPurchasing else { return }
        pendingItem = nil
        Task { [weak self] in
            await self?.purchase(item)
        }
    }

    // MARK: - Derived

    /// The balance as the screen draws it: the server's number, or "—".
    public var balanceText: String {
        balance.map { "\($0)" } ?? "—"
    }

    /// Transaction ledger, as the server listed it.
    public var ledger: [FlowLedgerEntry] {
        if case .loaded(_, let ledger) = loadState { return ledger }
        return []
    }

    /// Every shop item the server listed — none dropped, unknown types included.
    public var shopItems: [ShopItem] {
        if case .loaded(let items) = shopLoadState { return items }
        return []
    }

    /// What the reader can do with `item`, decided only from server facts.
    public func action(for item: ShopItem) -> ShopItemAction {
        if item.meetsTierGate == false, let gate = item.tierGate {
            return .needsTier(gate)
        }
        guard let balance else { return .balanceUnknown }
        return balance >= item.ipCost ? .buy : .cannotAfford
    }

    // MARK: - Private

    func performFetch(forceRefresh: Bool) async {
        do {
            let read = try await repository.readFlowPoints(forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            adoptBalance(read.value.balance, statedAt: read.fetchedAt)
            rewards = Self.rewardsOffered ? (read.value.rewards ?? []) : []
            loadState = .loaded(balance: read.value.balance, ledger: read.value.ledger ?? [])
            freshness = read.freshness
            refreshFailure = nil
        } catch where error.isCancellation {
            // Superseded, including a cancelled request (`URLError.cancelled`), not failed (V4-02).
            return
        } catch {
            guard !Task.isCancelled else { return }
            let appError = error as? AppError
                ?? .server(code: "unknown", message: error.localizedDescription, requestId: nil)
            if case .loaded = loadState {
                refreshFailure = appError
            } else {
                loadState = .error(appError)
            }
        }
    }

    func performShopFetch(forceRefresh: Bool) async {
        do {
            let read = try await repository.readShop(forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            if let shopBalance = read.value.balance {
                adoptBalance(shopBalance, statedAt: read.fetchedAt)
            }
            shopLoadState = .loaded(read.value.items)
            shopFreshness = read.freshness
            shopRefreshFailure = nil
        } catch where error.isCancellation {
            // Superseded, including a cancelled request (`URLError.cancelled`), not failed (V4-02).
            return
        } catch {
            guard !Task.isCancelled else { return }
            let appError = error as? AppError
                ?? .server(code: "unknown", message: error.localizedDescription, requestId: nil)
            if case .loaded = shopLoadState {
                // The shop's own ledger: the points tab is not marked (V2-10).
                shopRefreshFailure = appError
            } else {
                shopLoadState = .error(appError)
            }
        }
    }

    private func adoptBalance(_ value: Int, statedAt: Date) {
        if let balanceStatedAt, statedAt < balanceStatedAt { return }
        balance = value
        balanceStatedAt = statedAt
    }

    func purchase(_ item: ShopItem) async {
        isPurchasing = true
        purchaseOutcome = nil
        defer { isPurchasing = false }
        do {
            let response = try await repository.purchaseShopItem(itemId: item.id)
            adoptBalance(response.balance, statedAt: Date())
            purchaseOutcome = .purchased(itemId: response.itemId, balance: response.balance)
        } catch let appError as AppError {
            purchaseOutcome = ShopPurchaseOutcome.classify(appError)
        } catch {
            purchaseOutcome = .failed(message: error.localizedDescription)
        }
        // Whatever happened, the server's balance and catalogue are re-read.
        await performFetch(forceRefresh: true)
        await performShopFetch(forceRefresh: true)
    }
}

// MARK: - ShopItemAction

/// What the reader can do with a shop item, from server facts only.
public enum ShopItemAction: Equatable {
    /// The server's balance covers the price.
    case buy
    /// The server's balance does not cover the price.
    case cannotAfford
    /// The server says the reader's tier is below the item's gate.
    case needsTier(TierKey)
    /// No balance has been stated yet: affordability is unknown, so no buy.
    case balanceUnknown
}
