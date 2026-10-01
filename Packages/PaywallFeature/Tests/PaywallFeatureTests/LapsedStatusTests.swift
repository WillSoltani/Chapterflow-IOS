import Foundation
import Testing
import CoreKit
import Networking
@testable import PaywallFeature

private typealias SubscriptionStatus = PaywallFeature.SubscriptionStatus

/// CL-050 (LAPSED), paywall half; red-team target F. A StoreKit lapsed or
/// billing-retry status survives a backend FREE answer, so the win-back offer and
/// the billing banner can show; neither ever grants access (invariant 9).
@Suite("Lapsed status survives backend FREE (CL-050, invariant 9)")
@MainActor
struct LapsedStatusTests {

    private func refreshed(storeKit status: SubscriptionStatus, entitlements: String) async -> PaywallModel {
        let api = MockAPIClient()
        await stubEntitlements(api, body: entitlements)
        let model = PaywallModel(
            storeKitService: ScriptedStoreKitService(status: status),
            apiClient: api
        )
        await model.refreshEntitlement()
        return model
    }

    @Test("StoreKit .expired + backend FREE → isLapsed, isPro false")
    func expiredSurvivesFree() async {
        let model = await refreshed(
            storeKit: .expired(productID: "com.chapterflow.pro.annual"),
            entitlements: DeployedEntitlementBodies.free
        )
        #expect(model.subscriptionStatus == .expired(productID: "com.chapterflow.pro.annual"))
        #expect(model.subscriptionStatus.isLapsed)
        #expect(!model.subscriptionStatus.isPro)
        #expect(model.proSource == nil)
    }

    @Test("StoreKit .revoked + backend FREE → isLapsed, isPro false")
    func revokedSurvivesFree() async {
        let model = await refreshed(storeKit: .revoked, entitlements: DeployedEntitlementBodies.free)
        #expect(model.subscriptionStatus.isLapsed)
        #expect(!model.subscriptionStatus.isPro)
    }

    @Test("StoreKit .inBillingRetry + backend FREE → requiresAttention, isPro false")
    func billingRetrySurvivesFree() async {
        let model = await refreshed(
            storeKit: .inBillingRetry(productID: "com.chapterflow.pro.monthly"),
            entitlements: DeployedEntitlementBodies.free
        )
        #expect(model.subscriptionStatus.requiresAttention)
        #expect(!model.subscriptionStatus.isPro)
    }

    @Test("a local StoreKit 'active' the server has not confirmed never grants Pro")
    func localActiveNeverGrants() async {
        for status: SubscriptionStatus in [
            .subscribed(productID: "com.chapterflow.pro.monthly", expirationDate: nil),
            .inGracePeriod(productID: "com.chapterflow.pro.monthly", expirationDate: nil),
        ] {
            let model = await refreshed(storeKit: status, entitlements: DeployedEntitlementBodies.free)
            #expect(model.subscriptionStatus == .notSubscribed)
            #expect(!model.subscriptionStatus.isPro)
        }
    }

    @Test("the not-Pro mapping keeps exactly the lapsed and billing-retry states")
    func notProMappingIsExact() {
        let kept: [SubscriptionStatus] = [
            .expired(productID: "p"), .revoked, .inBillingRetry(productID: "p"),
        ]
        for status in kept {
            #expect(PaywallModel.statusWhenServerIsNotPro(status) == status)
            #expect(!PaywallModel.statusWhenServerIsNotPro(status).isPro)
        }
        let dropped: [SubscriptionStatus] = [
            .unknown, .notSubscribed, .pending,
            .subscribed(productID: "p", expirationDate: nil),
            .inGracePeriod(productID: "p", expirationDate: nil),
        ]
        for status in dropped {
            #expect(PaywallModel.statusWhenServerIsNotPro(status) == .notSubscribed)
        }
    }

    @Test("a failed entitlement read keeps the last known status")
    func failedReadKeepsStatus() async {
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let model = PaywallModel(
            storeKitService: ScriptedStoreKitService(status: .expired(productID: "p")),
            apiClient: api,
            initialStatus: .unknown
        )
        await model.refreshEntitlement()
        #expect(model.subscriptionStatus == .unknown)
    }
}
