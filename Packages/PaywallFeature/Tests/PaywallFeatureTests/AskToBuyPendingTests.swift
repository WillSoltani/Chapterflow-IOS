import Foundation
import Testing
import CoreKit
import Networking
import SwiftUI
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

// Render guards for the W2-PAYWALL notice states (Ask-to-Buy, unconfirmed
// purchase, restore outcomes, needs help): renders the real screen off-screen
// with `ImageRenderer` at phone size, light/dark and AX5 type, and asserts a
// non-empty bitmap (same harness as PaywallRenderGuardTests).

@MainActor
@Suite("Paywall — notice render guards")
struct PaywallNoticeRenderGuardTests {

    private func renders(_ view: some View) -> Bool {
        let renderer = ImageRenderer(content: view.frame(width: 393, height: 852))
        renderer.scale = 2
#if canImport(AppKit)
        return renderer.nsImage != nil
#else
        return renderer.uiImage != nil
#endif
    }

    @Test("every notice state renders in light, dark and AX5")
    func noticeStatesRender() {
        let models: [(String, () -> PaywallModel)] = [
            ("pending approval", { previewPaywallModelWithNotices(purchaseState: .pendingApproval) }),
            ("awaiting confirmation", { previewPaywallModelWithNotices(purchaseState: .awaitingConfirmation) }),
            ("nothing to restore", { previewPaywallModelWithNotices(restoreOutcome: .nothingToRestore) }),
            ("restore not confirmed", { previewPaywallModelWithNotices(restoreOutcome: .foundButNotConfirmed) }),
            ("restore failed", { previewPaywallModelWithNotices(restoreOutcome: .failed("Offline")) }),
            ("needs help", {
                previewPaywallModelWithNotices(needsHelp: PurchaseNeedsHelp(reason: .familySharingUnsupported))
            }),
        ]
        for (name, make) in models {
            #expect(!make().notices.isEmpty, "\(name) has a notice")
            #expect(renders(PaywallView(model: make()).environment(\.colorScheme, .light)), "\(name) — light")
            #expect(renders(PaywallView(model: make()).environment(\.colorScheme, .dark)), "\(name) — dark")
            #expect(renders(PaywallView(model: make()).environment(\.dynamicTypeSize, .accessibility5)), "\(name) — AX5")
        }
    }
}
