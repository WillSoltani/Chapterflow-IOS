import SwiftUI
import StoreKit
import CoreKit
import Models
import Networking
#if canImport(UIKit)
import UIKit
#endif

// MARK: - PaywallModel

/// Observable model driving `PaywallView` and any gating presentation.
///
/// Owns the full paywall lifecycle: loads StoreKit products, fetches the
/// server's `paywall` object (benefits copy + pricing tiers), tracks analytics,
/// drives the purchase / restore flows, and exposes a `success` state so the
/// view can play a celebration before auto-dismissing.
@Observable
@MainActor
public final class PaywallModel {

    // MARK: - Public state

    public private(set) var productInfos: [StoreProductInfo] = []
    public internal(set) var subscriptionStatus: SubscriptionStatus = .unknown
    public internal(set) var purchaseState: PurchaseState = .idle
    public private(set) var isLoadingProducts = false
    public internal(set) var errorMessage: String?
    /// Benefits copy from the server's paywall object; `nil` while loading or
    /// on offline/error — the view falls back to the hardcoded ProBenefit set.
    public private(set) var serverBenefits: [String]?
    /// The presentation context injected at init time.
    public let context: PaywallContext
    /// The raw `proSource` field from the backend entitlement.
    ///
    /// Common values: `"stripe"`, `"apple"`, `"license"`, `"gift_code"`, `"admin"`.
    /// `nil` when the user is on the free tier or the entitlement hasn't loaded yet.
    /// Used by the paywall to show source-specific "already Pro" messaging.
    public internal(set) var proSource: String?

    /// What the last Restore Purchases ended in; `nil` before any restore, while
    /// one runs, or after a cancelled App Store sign-in (CL-052).
    public internal(set) var restoreOutcome: PaywallRestoreOutcome?

    /// A purchase the server will never accept for this account (CL-051/CL-118).
    /// Seeded from the account's rejection memory, so it survives relaunch; cleared
    /// only when the server confirms Pro.
    public internal(set) var needsHelp: PurchaseNeedsHelp?

    /// Product IDs for which the current user is eligible for an introductory offer.
    /// Populated by `loadProducts()` via `StoreKitService.introOfferEligibleProductIDs()`.
    public private(set) var eligibleIntroOfferProductIDs: Set<String> = []

    /// Win-back offer available for this lapsed user, or `nil` when not applicable.
    /// Shown when `subscriptionStatus` is `.expired` or `.revoked`.
    public private(set) var winBackDisplay: WinBackDisplayInfo? = nil

    /// Controls the system offer-code redemption sheet.
    /// Set to `true` by `redeemOfferCode()` and reset by the sheet on dismiss.
    public var showOfferCodeRedemption = false

    // MARK: - Dependencies

    let storeKitService: any StoreKitServicing
    let apiClient: any APIClientProtocol
    let analytics: any AnalyticsClient

    /// The account's memory of permanently rejected Apple transactions
    /// (`EntitlementService.rejectionMemory`), or `nil` in previews and tests that
    /// do not exercise it. Read after every refresh, purchase and restore; it is not
    /// observable itself.
    let rejectionMemory: PermanentRejectionStore?

    /// The product whose purchase is waiting for approval or for the server's
    /// confirmation, so a later confirmation can name it in `.success`.
    var awaitingProductID: String?

    /// Live `Product` objects keyed by product ID, used at purchase time.
    var liveProducts: [String: Product] = [:]

    /// Owns the entitlement-change listener. The ``TaskSlot`` cancels it when
    /// this model is torn down (its `isolated deinit` runs the cancellation on
    /// the main actor), so no `nonisolated(unsafe)` opt-out is needed here.
    private let entitlementListenerSlot = TaskSlot()

    // MARK: - Init

    public init(
        storeKitService: any StoreKitServicing,
        apiClient: any APIClientProtocol,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        context: PaywallContext = .settings,
        initialProductInfos: [StoreProductInfo] = [],
        initialStatus: SubscriptionStatus = .unknown,
        rejectionMemory: PermanentRejectionStore? = nil
    ) {
        self.storeKitService = storeKitService
        self.apiClient = apiClient
        self.analytics = analytics
        self.context = context
        self.productInfos = initialProductInfos
        self.subscriptionStatus = initialStatus
        self.rejectionMemory = rejectionMemory
        syncNeedsHelpFromMemory()
    }

    /// Injects pre-built state for Xcode Previews and unit tests.
    func inject(
        productInfos: [StoreProductInfo],
        status: SubscriptionStatus,
        proSource: String? = nil,
        serverBenefits: [String]? = nil,
        winBackDisplay: WinBackDisplayInfo? = nil,
        purchaseState: PurchaseState = .idle,
        restoreOutcome: PaywallRestoreOutcome? = nil,
        needsHelp: PurchaseNeedsHelp? = nil
    ) {
        self.productInfos = productInfos
        self.subscriptionStatus = status
        self.proSource = proSource
        self.serverBenefits = serverBenefits
        self.winBackDisplay = winBackDisplay
        self.purchaseState = purchaseState
        self.restoreOutcome = restoreOutcome
        self.needsHelp = needsHelp
    }

    // MARK: - On-appear

    /// Call once from `PaywallView.task`. Loads products, fetches server paywall
    /// data, fires the `paywall_viewed` analytics event, and checks offer eligibility.
    public func onAppear() async {
        analytics.track(.paywallViewed(source: context.analyticsSource))
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.loadProducts() }
            group.addTask { await self.fetchServerPaywall() }
            group.addTask { await self.refreshEntitlement() }
            group.addTask { await self.fetchWinBackDisplay() }
        }
        if selectedProductID == nil {
            selectedProductID = productInfos.first?.id
        }
    }

    // MARK: - Selected product (exposed so views can bind)

    public private(set) var selectedProductID: String?

    // MARK: - Savings

    /// Percentage saved on the annual plan vs paying monthly for 12 months.
    /// Returns `nil` when both products aren't loaded or prices are unavailable.
    public var annualSavingsPercent: Int? {
        guard let annual = productInfos.first(where: { $0.periodLabel == "year" }),
              let monthly = productInfos.first(where: { $0.periodLabel == "month" }),
              let annualPrice = annual.priceDecimalValue,
              let monthlyPrice = monthly.priceDecimalValue,
              monthlyPrice > 0 else { return nil }
        let twelveMonths = monthlyPrice * 12
        guard twelveMonths > annualPrice else { return nil }
        let ratio = NSDecimalNumber(decimal: (twelveMonths - annualPrice) / twelveMonths).doubleValue
        let pct = Int(ratio * 100)
        return pct > 0 ? pct : nil
    }

    public func selectProduct(_ productID: String) {
        selectedProductID = productID
    }

    // MARK: - Lifecycle

    /// Begins observing `StoreKitService.entitlementChanges` and refreshes the
    /// entitlement from the backend whenever StoreKit signals a change.
    /// Call once on `onAppear` / app launch.
    public func startListening() {
        guard !entitlementListenerSlot.isRunning else { return }
        let stream = storeKitService.entitlementChanges
        entitlementListenerSlot.start { [weak self] in
            for await _ in stream {
                await self?.refreshEntitlement()
            }
        }
    }

    // MARK: - Product loading

    /// Fetches products from the App Store, checks intro-offer eligibility, and
    /// populates `productInfos`. Only eligible users see trial/intro pricing.
    public func loadProducts() async {
        isLoadingProducts = true
        errorMessage = nil
        defer { isLoadingProducts = false }

        do {
            let products = try await storeKitService.loadProducts()
            let eligibleIDs = await storeKitService.introOfferEligibleProductIDs()
            liveProducts = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
            eligibleIntroOfferProductIDs = eligibleIDs
            productInfos = products.map { product in
                StoreProductInfo(
                    product: product,
                    isPopular: products.first?.id == product.id,
                    isEligibleForIntroOffer: eligibleIDs.contains(product.id)
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Server paywall data

    /// Fetches the backend `paywall` object (benefits copy + pricing-tier metadata).
    /// Failure is non-fatal — the view falls back to hardcoded benefits.
    private func fetchServerPaywall() async {
        do {
            let response: EntitlementResponse = try await apiClient.send(Endpoints.getEntitlements())
            if let paywall = response.paywall, !paywall.benefits.isEmpty {
                serverBenefits = paywall.benefits
            }
        } catch {
            // Non-fatal — hardcoded benefits remain in place.
        }
    }

    // MARK: - Win-back offer

    /// Fetches the best eligible win-back offer for lapsed users.
    private func fetchWinBackDisplay() async {
        winBackDisplay = await storeKitService.winBackDisplayInfo()
    }

    // MARK: - Offer code redemption

    /// Triggers the system offer-code redemption sheet.
    ///
    /// The resulting transaction arrives through `Transaction.updates` in
    /// `StoreKitService`, which posts it to the backend and fires
    /// `entitlementChanges` — no additional action needed here.
    public func redeemOfferCode() {
        showOfferCodeRedemption = true
    }

    // MARK: - Manage subscription

    /// Opens the App Store subscription management page.
    public func openManageSubscriptions() {
        #if canImport(UIKit)
        guard let url = URL(string: "https://apps.apple.com/account/subscriptions") else { return }
        Task {
            await UIApplication.shared.open(url)
        }
        #endif
    }
}
