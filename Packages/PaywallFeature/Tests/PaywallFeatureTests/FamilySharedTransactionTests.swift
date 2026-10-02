import Foundation
import Testing
import StoreKit
import CoreKit
import Networking
@testable import PaywallFeature

/// CL-118 (FAMILY), red-team target K: a family-shared transaction is never posted
/// (OD-05: Family Sharing disabled; the deployed route answers
/// `400 family_shared_not_supported`, `apple-verify-service-core.ts:125-130`). It is
/// recorded in the account's rejection memory and surfaces "Family Sharing isn't supported".
@Suite("Family-shared transactions (CL-118)")
@MainActor
struct FamilySharedTransactionTests {

    @Test("a family-shared transaction is never posted, is recorded, and surfaces 'Family Sharing isn't supported'")
    func familySharedIsNeverPosted() async throws {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        let api = MockAPIClient()
        // Even a 2xx stub must not be reached.
        await stubVerify(api, body: DeployedAppleVerifyBodies.active)
        let finishes = FinishCounter()
        let source = CandidateSource([
            verifiedCandidate(transactionID: 700, ownership: .familyShared, finishes: finishes),
        ])
        let service = makeVerdictService(api: api, source: source, memory: memory)

        let automatic = try await service.verifyCurrentEntitlements()
        #expect(automatic.map(\.result) == [.rejected(.familySharingUnsupported)])

        let listener = await service.processTransactionUpdate(
            candidate: verifiedCandidate(transactionID: 701, originalTransactionID: 700, ownership: .familyShared, finishes: finishes)
        )
        #expect(listener?.result == .rejected(.familySharingUnsupported))

        let restore = try await service.restorePurchases()
        #expect(restore == .needsHelp(.familySharingUnsupported))

        #expect(await verifyPostCount(api) == 0)
        #expect(await finishes.calls == 0)
        #expect(await service.entitlementChangeCountForTesting == 0)
        #expect(memory.rejections.map(\.reason) == [.familySharingUnsupported])
        #expect(memory.rejections.first?.serverCode == nil)
        #expect(PermanentRejectionReason.familySharingUnsupported.userFacingSummary.contains("Family Sharing isn't supported"))
        #expect(StoreKitServiceError.rejected(.familySharingUnsupported).errorDescription?
            .contains("Family Sharing isn't supported") == true)
        await service.stop()
    }

    @Test("a purchased transaction alongside a family-shared one is still posted")
    func purchasedAlongsideFamilySharedIsPosted() async throws {
        let api = MockAPIClient()
        await stubVerify(api, body: DeployedAppleVerifyBodies.active)
        let finishes = FinishCounter()
        let source = CandidateSource([
            verifiedCandidate(transactionID: 710, ownership: .familyShared, finishes: finishes),
            verifiedCandidate(transactionID: 711, productID: "com.chapterflow.pro.annual", finishes: finishes),
        ])
        let service = makeVerdictService(api: api, source: source)

        let restore = try await service.restorePurchases()
        guard case .restored(let replies) = restore else {
            Issue.record("expected .restored, got \(restore)")
            return
        }
        #expect(replies.count == 1)
        #expect(await verifyPostCount(api) == 1)
        #expect(await finishes.calls == 1)
        await service.stop()
    }

    @Test("StoreKit ownership maps family-shared to the value seam")
    func ownershipMapping() {
        #expect(StoreKitOwnership(Transaction.OwnershipType.familyShared) == .familyShared)
        #expect(StoreKitOwnership(Transaction.OwnershipType.purchased) == .purchased)
    }
}
