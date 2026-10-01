import Foundation
import Testing
import StoreKit
import CoreKit
import Networking
@testable import PaywallFeature

/// CL-052 (RESTORE), paywall half; red-team target C. Every Restore Purchases the
/// user did not cancel ends in exactly one visible, distinct outcome (invariant 5);
/// it never returns silently to "Restore Purchases".
@Suite("Restore outcomes (CL-052, invariant 5)")
@MainActor
struct RestoreOutcomeTests {

    private func restore(
        _ result: RestoreResult? = nil,
        error: (any Error & Sendable)? = nil,
        entitlements: String = DeployedEntitlementBodies.free
    ) async -> PaywallModel {
        let api = MockAPIClient()
        await stubEntitlements(api, body: entitlements)
        let service = ScriptedStoreKitService(
            restoreResult: result ?? .nothingToRestore,
            restoreError: error
        )
        let model = PaywallModel(storeKitService: service, apiClient: api)
        await model.restorePurchases()
        return model
    }

    @Test("zero entitling transactions → nothing-to-restore message for this Apple ID")
    func nothingToRestore() async {
        let model = await restore(.nothingToRestore)
        #expect(model.restoreOutcome == .nothingToRestore)
        #expect(model.purchaseState == .idle)
        let notice = model.notices.first
        #expect(model.notices.count == 1)
        #expect(notice?.kind == .restoreNothingFound)
        #expect(notice?.message == "No previous purchase was found for this Apple ID.")
    }

    @Test("a transient verify failure → found-but-not-confirmed with a retry (not nothing)")
    func transientIsFoundButNotConfirmed() async {
        let model = await restore(.foundButNotConfirmed)
        #expect(model.restoreOutcome == .foundButNotConfirmed)
        #expect(model.notices.map(\.kind) == [.restoreNotConfirmed])
        #expect(model.notices.first?.action == .retryRestore)
    }

    @Test("a server 2xx that confirms no Pro → found-but-not-confirmed, never restored")
    func restoredWithoutProIsNotConfirmed() async throws {
        let model = await restore(.restored([try verifyReply(DeployedAppleVerifyBodies.expiredFallback)]))
        #expect(model.restoreOutcome == .foundButNotConfirmed)
        #expect(model.purchaseState == .idle)
    }

    @Test("a reply that confirms PRO → restored and success")
    func restoredWithProIsRestored() async throws {
        let model = await restore(.restored([try verifyReply(DeployedAppleVerifyBodies.active)]))
        #expect(model.restoreOutcome == .restored)
        #expect(model.purchaseState == .success(productID: ""))
    }

    @Test("a permanent rejection → needs help with its reason and the support link")
    func permanentIsNeedsHelp() async {
        let model = await restore(.needsHelp(.familySharingUnsupported))
        #expect(model.restoreOutcome == .needsHelp(.familySharingUnsupported))
        #expect(model.needsHelp == PurchaseNeedsHelp(reason: .familySharingUnsupported))
        #expect(model.notices.map(\.kind) == [.needsHelp(.familySharingUnsupported)])
        #expect(model.notices.first?.action == .contactSupport(ChapterFlowWebLinks.support))
    }

    @Test("a sync error → failed, with the error rendered and a retry")
    func syncErrorIsFailed() async {
        let model = await restore(error: AppError.offline)
        guard case .failed(let message) = model.restoreOutcome else {
            Issue.record("expected .failed, got \(String(describing: model.restoreOutcome))")
            return
        }
        #expect(!message.isEmpty)
        #expect(model.errorMessage != nil)
        #expect(model.notices.map(\.kind) == [.restoreFailed])
        #expect(model.notices.first?.action == .retryRestore)
    }

    @Test("user-cancelled App Store sign-in → no error and no outcome")
    func userCancelledShowsNoError() async {
        let model = await restore(.userCancelled)
        #expect(model.restoreOutcome == nil)
        #expect(model.errorMessage == nil)
        #expect(model.purchaseState == .idle)
        #expect(model.notices.isEmpty)
    }

    @Test("the five outcomes are distinct and none of them is a silent idle")
    func outcomesAreDistinct() async throws {
        var seen: [PaywallRestoreOutcome] = []
        for result: RestoreResult in [
            .restored([try verifyReply(DeployedAppleVerifyBodies.active)]),
            .nothingToRestore,
            .foundButNotConfirmed,
            .needsHelp(.purchaseNotSupported),
        ] {
            let model = await restore(result)
            let outcome = try #require(model.restoreOutcome)
            seen.append(outcome)
        }
        let failed = await restore(error: AppError.offline)
        seen.append(try #require(failed.restoreOutcome))
        #expect(seen.count == 5)
        for (index, outcome) in seen.enumerated() {
            #expect(!seen[(index + 1)...].contains(outcome))
        }
    }
}
