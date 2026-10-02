import Foundation
import Testing
import CoreKit
import Networking
@testable import PaywallFeature

/// CL-004 (VERIFY), paywall half; red-team target B. After `.purchased`, the paywall
/// shows `.success` only when the server confirmed Pro for this account: the verify
/// reply's entitlement, or the follow-up `GET /book/me/entitlements`. A verify `2xx`
/// without Pro, or a failed follow-up read, is the honest `.awaitingConfirmation`
/// state, never "purchase failed" (invariant 3).
@Suite("Purchase confirmation (CL-004, invariant 3)")
@MainActor
struct PurchaseConfirmationTests {

    // MARK: Win-back CTA (purchaseWinBack)

    @Test("a purchased result whose follow-up GET says FREE never reaches .success")
    func followUpFreeIsNotSuccess() async throws {
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        let service = ScriptedStoreKitService(
            purchaseResult: .purchased(try verifyReply(DeployedAppleVerifyBodies.expiredFallback))
        )
        let model = makeWinBackPaywall(service: service, api: api)

        await model.purchaseWinBack()

        #expect(model.purchaseState == .awaitingConfirmation)
        #expect(model.errorMessage == nil)
        #expect(model.notices.map(\.kind) == [.purchaseNotConfirmed])
        #expect(model.notices.first?.action == .checkAgain)
    }

    @Test("a purchased result whose refresh throws never reaches .success and never says failed")
    func followUpFailureIsNotSuccess() async throws {
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let service = ScriptedStoreKitService(
            purchaseResult: .purchased(try verifyReply(DeployedAppleVerifyBodies.expiredFallback))
        )
        let model = makeWinBackPaywall(service: service, api: api)

        await model.purchaseWinBack()

        #expect(model.purchaseState == .awaitingConfirmation)
        if case .failed = model.purchaseState { Issue.record("an accepted purchase must never read as failed") }
        #expect(model.errorMessage == nil)
    }

    @Test("a verify reply that confirms PRO reaches .success even when the follow-up read fails")
    func replyConfirmingProIsSuccess() async throws {
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let service = ScriptedStoreKitService(
            purchaseResult: .purchased(try verifyReply(DeployedAppleVerifyBodies.active))
        )
        let model = makeWinBackPaywall(service: service, api: api)

        await model.purchaseWinBack()

        #expect(model.purchaseState == .success(productID: "com.chapterflow.pro.annual"))
    }

    @Test("a reply without Pro but a follow-up GET that confirms PRO reaches .success")
    func followUpProIsSuccess() async throws {
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.proApple)
        let service = ScriptedStoreKitService(
            purchaseResult: .purchased(try verifyReply(DeployedAppleVerifyBodies.expiredFallback))
        )
        let model = makeWinBackPaywall(service: service, api: api)

        await model.purchaseWinBack()

        #expect(model.purchaseState == .success(productID: "com.chapterflow.pro.annual"))
        #expect(model.subscriptionStatus.isPro)
    }

    // MARK: Standard CTA (the shared runPurchase path purchase(productID:) uses)

    @Test("the standard purchase path: FREE follow-up → awaiting confirmation; PRO → success")
    func standardPathConfirmsOnlyOnServerPro() async throws {
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        let model = PaywallModel(storeKitService: ScriptedStoreKitService(), apiClient: api)
        let notPro = try verifyReply(DeployedAppleVerifyBodies.revokedFallback)

        await model.runPurchase(productID: "com.chapterflow.pro.monthly") { .purchased(notPro) }
        #expect(model.purchaseState == .awaitingConfirmation)

        let pro = try verifyReply(DeployedAppleVerifyBodies.active)
        await model.runPurchase(productID: "com.chapterflow.pro.monthly") { .purchased(pro) }
        #expect(model.purchaseState == .success(productID: "com.chapterflow.pro.monthly"))
    }

    @Test("Check Again moves an unconfirmed purchase to .success once the server confirms PRO")
    func checkAgainConfirms() async throws {
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let service = ScriptedStoreKitService(
            purchaseResult: .purchased(try verifyReply(DeployedAppleVerifyBodies.expiredFallback))
        )
        let model = makeWinBackPaywall(service: service, api: api)
        await model.purchaseWinBack()
        #expect(model.purchaseState == .awaitingConfirmation)

        await model.checkPurchaseConfirmation()
        #expect(model.purchaseState == .awaitingConfirmation)

        await stubEntitlements(api, body: DeployedEntitlementBodies.proApple)
        await model.checkPurchaseConfirmation()
        #expect(model.purchaseState == .success(productID: "com.chapterflow.pro.annual"))
        #expect(model.notices.isEmpty)
    }

    @Test("an unconfirmed purchase disables the purchase CTAs (no double purchase)")
    func awaitingConfirmationDisablesCTAs() {
        #expect(PurchaseState.awaitingConfirmation.disablesPurchaseCTAs)
        #expect(!PurchaseState.awaitingConfirmation.isInProgress)
    }

    @Test("a permanently rejected purchase shows the needs-help state, not an error")
    func rejectedPurchaseIsNeedsHelp() async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        let service = ScriptedStoreKitService(
            purchaseError: StoreKitServiceError.rejected(.linkedToAnotherAccount)
        )
        let model = makeWinBackPaywall(service: service, api: api)

        await model.purchaseWinBack()

        #expect(model.purchaseState == .idle)
        #expect(model.errorMessage == nil)
        #expect(model.needsHelp == PurchaseNeedsHelp(reason: .linkedToAnotherAccount))
        #expect(model.notices.map(\.kind) == [.needsHelp(.linkedToAnotherAccount)])
    }
}
