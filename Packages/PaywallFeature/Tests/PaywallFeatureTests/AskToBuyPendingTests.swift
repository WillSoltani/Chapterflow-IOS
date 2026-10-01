import Foundation
import Testing
import CoreKit
import Networking
@testable import PaywallFeature

/// CL-117 (ASK-TO-BUY); red-team target L. While a deferred purchase waits for
/// approval, every purchase CTA is disabled and a purchase-state-driven banner
/// explains it; a later server-confirmed Pro leaves `.pendingApproval`
/// (invariant 15). `PurchaseState.pendingApproval.isInProgress` keeps its meaning.
@Suite("Ask-to-Buy pending approval (CL-117, invariant 15)")
@MainActor
struct AskToBuyPendingTests {

    @Test("pendingApproval disables the standard and win-back CTAs; isInProgress stays false")
    func pendingDisablesCTAs() {
        #expect(PurchaseState.pendingApproval.disablesPurchaseCTAs)
        #expect(!PurchaseState.pendingApproval.isInProgress)
    }

    @Test("idle and failed leave the CTAs enabled; in-flight work disables them")
    func predicateIsExact() {
        #expect(!PurchaseState.idle.disablesPurchaseCTAs)
        #expect(!PurchaseState.failed("x").disablesPurchaseCTAs)
        #expect(PurchaseState.purchasing.disablesPurchaseCTAs)
        #expect(PurchaseState.restoring.disablesPurchaseCTAs)
    }

    @Test("a deferred purchase yields the approval banner text driven by the purchase state")
    func pendingYieldsBanner() async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        let model = makeWinBackPaywall(
            service: ScriptedStoreKitService(purchaseResult: .pending),
            api: api
        )

        await model.purchaseWinBack()

        #expect(model.purchaseState == .pendingApproval)
        #expect(model.purchaseState.disablesPurchaseCTAs)
        // The banner keys off the purchase state, not subscriptionStatus.
        #expect(model.subscriptionStatus != .pending)
        let notice = model.notices.first
        #expect(model.notices.count == 1)
        #expect(notice?.kind == .pendingApproval)
        #expect(notice?.message == "Your request was sent for approval. Pro unlocks once it's approved.")
    }

    @Test("a later server-confirmed Pro leaves pendingApproval for the confirmed state")
    func laterConfirmedProLeavesPending() async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        let model = makeWinBackPaywall(
            service: ScriptedStoreKitService(purchaseResult: .pending),
            api: api
        )
        await model.purchaseWinBack()
        #expect(model.purchaseState == .pendingApproval)

        // Still FREE: stays pending.
        await model.refreshEntitlement()
        #expect(model.purchaseState == .pendingApproval)

        // The parent approved; Transaction.updates verified it; the server now says PRO.
        await stubEntitlements(api, body: DeployedEntitlementBodies.proApple)
        await model.refreshEntitlement()
        #expect(model.purchaseState == .success(productID: "com.chapterflow.pro.annual"))
        #expect(model.notices.isEmpty)
    }
}
