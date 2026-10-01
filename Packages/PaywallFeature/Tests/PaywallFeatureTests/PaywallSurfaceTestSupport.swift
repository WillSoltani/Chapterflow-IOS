import Foundation
import StoreKit
import CoreKit
import Networking
@testable import PaywallFeature

// Shared support for the W2-PAYWALL stage-2 surface suites (PurchaseConfirmationTests,
// RestoreOutcomeTests, LapsedStatusTests, AskToBuyPendingTests,
// PurchaseNeedsHelpStateTests, BillingCopySteeringTests).

/// The entitlement read path.
let entitlementsPath = "/book/me/entitlements"

/// Deployed `200` bodies of `GET /book/me/entitlements`, shaped exactly as the
/// deployed route builds them: `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/me/entitlements/route.ts:39-61` (`bookOk({ entitlement: {...},
/// paywall: {...} })`; `proSource`, `currentPeriodEnd`, `licenseKey` and
/// `licenseExpiresAt` are omitted when undefined). The paywall tier is
/// `PRICING_TIER_DISPLAY.monthly` (`lib/pricing.test.ts:97-102`).
enum DeployedEntitlementBodies {
    private static let paywall = #""paywall":{"price":"$7.99","pricingTiers":[{"interval":"monthly","price":"$7.99","label":"$7.99 CAD/month","period":"month"}],"benefits":["Unlock unlimited books","Continue progress across devices","Get advanced learning modes as they ship"]}"#

    /// No entitlement record: every fallback of `route.ts:41-51`.
    static let free = #"{"entitlement":{"plan":"FREE","proStatus":"inactive","freeBookSlots":1,"unlockedBookIds":[],"unlockedBooksCount":0,"remainingFreeStarts":1,"cancelAtPeriodEnd":false},"# + paywall + "}"

    /// An Apple Pro record.
    static let proApple = #"{"entitlement":{"plan":"PRO","proStatus":"active","proSource":"apple","freeBookSlots":1,"unlockedBookIds":[],"unlockedBooksCount":0,"remainingFreeStarts":1,"currentPeriodEnd":"2026-10-26T12:00:00.000Z","cancelAtPeriodEnd":false},"# + paywall + "}"
}

func stubEntitlements(_ api: MockAPIClient, body: String) async {
    await api.setStub(.success(Data(body.utf8)), for: entitlementsPath)
}

func stubEntitlements(_ api: MockAPIClient, failure: AppError) async {
    await api.setStub(.failure(failure), for: entitlementsPath)
}

/// A verify reply as `StoreKitService` hands it to the paywall after a `2xx`.
func verifyReply(_ body: String) throws -> AppleVerifyReply {
    try JSONDecoder().decode(AppleVerifyReply.self, from: Data(body.utf8))
}

/// A `StoreKitServicing` double whose purchase, restore and status answers the
/// test scripts. `purchase(_:)` cannot be reached (a `Product` cannot be built in
/// tests), so the standard path is driven through `PaywallModel.runPurchase`.
actor ScriptedStoreKitService: StoreKitServicing {
    nonisolated let entitlementChanges: AsyncStream<Void> = AsyncStream { _ in }

    private var purchaseResult: PurchaseResult = .userCancelled
    private var purchaseError: (any Error & Sendable)?
    private var restoreResult: RestoreResult = .nothingToRestore
    private var restoreError: (any Error & Sendable)?
    private var status: PaywallFeature.SubscriptionStatus = .notSubscribed
    private(set) var winBackPurchaseCount = 0

    init(
        purchaseResult: PurchaseResult = .userCancelled,
        purchaseError: (any Error & Sendable)? = nil,
        restoreResult: RestoreResult = .nothingToRestore,
        restoreError: (any Error & Sendable)? = nil,
        status: PaywallFeature.SubscriptionStatus = .notSubscribed
    ) {
        self.purchaseResult = purchaseResult
        self.purchaseError = purchaseError
        self.restoreResult = restoreResult
        self.restoreError = restoreError
        self.status = status
    }

    func setStatus(_ status: PaywallFeature.SubscriptionStatus) { self.status = status }

    func loadProducts() async throws -> [Product] { [] }

    func purchase(_ product: Product) async throws -> PurchaseResult {
        if let purchaseError { throw purchaseError }
        return purchaseResult
    }

    func purchaseWithWinBack(productID: String, offerID: String) async throws -> PurchaseResult {
        winBackPurchaseCount += 1
        if let purchaseError { throw purchaseError }
        return purchaseResult
    }

    func restorePurchases() async throws -> RestoreResult {
        if let restoreError { throw restoreError }
        return restoreResult
    }

    func verifyCurrentEntitlements() async throws -> [StoreKitTransactionOutcome] { [] }

    func currentSubscriptionStatus() async throws -> PaywallFeature.SubscriptionStatus { status }

    func currentTransactionID() async -> UInt64? { nil }
}

let surfaceWinBack = WinBackDisplayInfo(
    productID: "com.chapterflow.pro.annual",
    productDisplayName: "Annual Pro",
    offerDisplayPrice: "Free",
    offerPeriodText: "7 days",
    regularDisplayPrice: "$49.99",
    regularPeriodLabel: "year",
    paymentMode: .freeTrial,
    offerID: "wb-1"
)

/// A paywall showing the win-back offer to a lapsed subscriber.
@MainActor
func makeWinBackPaywall(
    service: ScriptedStoreKitService,
    api: MockAPIClient,
    rejectionMemory: PermanentRejectionStore? = nil
) -> PaywallModel {
    let model = PaywallModel(storeKitService: service, apiClient: api, rejectionMemory: rejectionMemory)
    model.inject(
        productInfos: [],
        status: .expired(productID: "com.chapterflow.pro.annual"),
        winBackDisplay: surfaceWinBack
    )
    return model
}
