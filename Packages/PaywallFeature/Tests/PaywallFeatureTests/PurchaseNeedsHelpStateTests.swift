import Foundation
import Testing
import CoreKit
import Networking
import Persistence
@testable import PaywallFeature

/// CL-051 / CL-118 (REJECTED, FAMILY), paywall half of red-team target J. A
/// recorded permanent rejection shows the needs-help state with the reason category
/// and the OD-21 support page, survives relaunch for that account, is invisible to
/// another account, and clears when the server confirms Pro (invariant 13).
@Suite("Purchase needs help on the paywall (CL-051, invariant 13)")
@MainActor
struct PurchaseNeedsHelpStateTests {

    private func record(_ reason: PermanentRejectionReason, in memory: PermanentRejectionStore, id: UInt64 = 42) {
        memory.record(PermanentRejection(
            originalTransactionID: id,
            productID: "com.chapterflow.pro.monthly",
            reason: reason,
            serverCode: "transaction_already_claimed",
            recordedAt: Date(timeIntervalSince1970: 1_790_000_000)
        ))
    }

    @Test("a recorded permanent rejection shows needs-help with the support URL constant")
    func recordedRejectionIsVisible() {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        record(.linkedToAnotherAccount, in: memory)

        let model = PaywallModel(
            storeKitService: ScriptedStoreKitService(),
            apiClient: MockAPIClient(),
            rejectionMemory: memory
        )

        #expect(model.needsHelp == PurchaseNeedsHelp(reason: .linkedToAnotherAccount))
        #expect(model.needsHelp?.supportURL == ChapterFlowWebLinks.support)
        let notice = model.notices.first
        #expect(model.notices.count == 1)
        #expect(notice?.kind == .needsHelp(.linkedToAnotherAccount))
        #expect(notice?.action == .contactSupport(ChapterFlowWebLinks.support))
        #expect(notice?.message.contains(PermanentRejectionReason.linkedToAnotherAccount.userFacingSummary) == true)
    }

    @Test("it survives relaunch for the account and is invisible to a second account")
    func survivesRelaunchPerAccount() {
        let fixture = AccountDefaultsFixture()
        record(.familySharingUnsupported, in: PermanentRejectionStore(store: fixture.store(account: "A")))

        let relaunched = PaywallModel(
            storeKitService: ScriptedStoreKitService(),
            apiClient: MockAPIClient(),
            rejectionMemory: PermanentRejectionStore(store: fixture.store(account: "A"))
        )
        #expect(relaunched.needsHelp == PurchaseNeedsHelp(reason: .familySharingUnsupported))
        #expect(relaunched.notices.first?.message.contains("Family Sharing isn't supported") == true)

        let otherAccount = PaywallModel(
            storeKitService: ScriptedStoreKitService(),
            apiClient: MockAPIClient(),
            rejectionMemory: PermanentRejectionStore(store: fixture.store(account: "B"))
        )
        #expect(otherAccount.needsHelp == nil)
        #expect(otherAccount.notices.isEmpty)
    }

    @Test("a rejection recorded later by an automatic path appears after the next refresh")
    func laterRecordAppearsAfterRefresh() async {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        let model = PaywallModel(storeKitService: ScriptedStoreKitService(), apiClient: api, rejectionMemory: memory)
        #expect(model.needsHelp == nil)

        record(.purchaseNotSupported, in: memory)
        await model.refreshEntitlement()

        #expect(model.needsHelp == PurchaseNeedsHelp(reason: .purchaseNotSupported))
    }

    @Test("it clears when the server confirms Pro, and stays cleared after relaunch")
    func clearsOnServerConfirmedPro() async {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        record(.accountLinkUnavailable, in: memory)
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        let model = PaywallModel(storeKitService: ScriptedStoreKitService(), apiClient: api, rejectionMemory: memory)

        await model.refreshEntitlement()
        #expect(model.needsHelp != nil)

        await stubEntitlements(api, body: DeployedEntitlementBodies.proApple)
        await model.refreshEntitlement()
        #expect(model.needsHelp == nil)
        #expect(model.notices.isEmpty)
        // Resolved, never forgotten: the automatic paths keep skipping the
        // transaction (invariant 12; PermanentRejectionMemoryTests).
        #expect(memory.rejections.count == 1)
        #expect(memory.unresolvedRejections.isEmpty)

        let relaunched = PaywallModel(
            storeKitService: ScriptedStoreKitService(),
            apiClient: MockAPIClient(),
            rejectionMemory: PermanentRejectionStore(store: fixture.store(account: "A"))
        )
        #expect(relaunched.needsHelp == nil)
    }

    @Test("a failed entitlement read never clears it (unknown is not Pro)")
    func failedReadKeepsIt() async {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        record(.invalidTransaction, in: memory)
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let model = PaywallModel(storeKitService: ScriptedStoreKitService(), apiClient: api, rejectionMemory: memory)

        await model.refreshEntitlement()

        #expect(model.needsHelp == PurchaseNeedsHelp(reason: .invalidTransaction))
        #expect(memory.rejections.count == 1)
    }
}
