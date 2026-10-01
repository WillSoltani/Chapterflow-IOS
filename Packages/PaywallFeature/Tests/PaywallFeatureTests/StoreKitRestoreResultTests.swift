import Foundation
import Testing
import StoreKit
import CoreKit
import Networking
@testable import PaywallFeature

// MARK: - Restore results and per-transaction outcomes (W2-PAYWALL, CL-052 / CL-051)

/// `StoreKitService.restorePurchases()` returns exactly one `RestoreResult`, and
/// `verifyCurrentEntitlements()` reports each transaction instead of logging and
/// dropping it. Driven through the `currentEntitlements` and `AppStore.sync()` seams and
/// `MockAPIClient` with deployed verify bodies (`DeployedAppleVerifyBodies`).
@Suite("StoreKitService restore results")
@MainActor
struct StoreKitServiceRestoreResultTests {

    private struct SyncFailure: Error {}

    @Test("zero entitling transactions → nothing to restore, nothing posted")
    func nothingToRestore() async throws {
        let api = MockAPIClient()
        let service = makeVerdictService(api: api, source: CandidateSource([]))
        #expect(try await service.restorePurchases() == .nothingToRestore)
        #expect(await verifyPostCount(api) == 0)
        await service.stop()
    }

    @Test("a transient verify failure → found but not confirmed (not nothing-to-restore)")
    func transientIsFoundButNotConfirmed() async throws {
        let api = MockAPIClient()
        await stubVerify(api, failure: .offline)
        let finishes = FinishCounter()
        let service = makeVerdictService(
            api: api, source: CandidateSource([verifiedCandidate(transactionID: 800, finishes: finishes)])
        )
        #expect(try await service.restorePurchases() == .foundButNotConfirmed)
        #expect(await finishes.calls == 0)
        await service.stop()
    }

    @Test("a locally unverified transaction → found but not confirmed, never posted")
    func unverifiedIsFoundButNotConfirmed() async throws {
        let api = MockAPIClient()
        let service = makeVerdictService(
            api: api, source: CandidateSource([.unverified(productID: "com.chapterflow.pro.monthly")])
        )
        #expect(try await service.restorePurchases() == .foundButNotConfirmed)
        #expect(await verifyPostCount(api) == 0)
        await service.stop()
    }

    @Test("a permanent rejection → needs help with its reason")
    func permanentIsNeedsHelp() async throws {
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("transaction_already_claimed"))
        let finishes = FinishCounter()
        let service = makeVerdictService(
            api: api, source: CandidateSource([verifiedCandidate(transactionID: 810, finishes: finishes)])
        )
        #expect(try await service.restorePurchases() == .needsHelp(.linkedToAnotherAccount))
        #expect(await finishes.calls == 0)
        await service.stop()
    }

    @Test("an accepted transaction → restored with the server's verdict, finished once")
    func acceptedIsRestored() async throws {
        let api = MockAPIClient()
        await stubVerify(api, body: DeployedAppleVerifyBodies.active)
        let finishes = FinishCounter()
        let service = makeVerdictService(
            api: api, source: CandidateSource([verifiedCandidate(transactionID: 820, finishes: finishes)])
        )
        let result = try await service.restorePurchases()
        guard case .restored(let replies) = result else {
            Issue.record("expected .restored, got \(result)")
            return
        }
        #expect(replies.map(\.confirmsPro) == [true])
        #expect(await finishes.calls == 1)
        await service.stop()
    }

    @Test("a cancelled App Store sign-in → user cancelled, no error and nothing posted")
    func userCancelledSync() async throws {
        let api = MockAPIClient()
        let finishes = FinishCounter()
        let service = makeVerdictService(
            api: api,
            source: CandidateSource([verifiedCandidate(transactionID: 830, finishes: finishes)]),
            sync: { throw StoreKitError.userCancelled }
        )
        #expect(try await service.restorePurchases() == .userCancelled)
        #expect(await verifyPostCount(api) == 0)
        await service.stop()
    }

    @Test("an AppStore.sync() failure is thrown (the failed outcome)")
    func syncFailureThrows() async {
        let api = MockAPIClient()
        let service = makeVerdictService(api: api, sync: { throw SyncFailure() })
        await #expect(throws: SyncFailure.self) {
            _ = try await service.restorePurchases()
        }
        await service.stop()
    }

    @Test("verifyCurrentEntitlements reports one outcome per transaction instead of dropping failures")
    func verifyCurrentEntitlementsReportsOutcomes() async throws {
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("entitlement_confirmation_unavailable"))
        let finishes = FinishCounter()
        let service = makeVerdictService(api: api, source: CandidateSource([
            verifiedCandidate(transactionID: 840, finishes: finishes),
            .unverified(productID: "com.chapterflow.pro.annual"),
        ]))
        let outcomes = try await service.verifyCurrentEntitlements()
        #expect(outcomes == [
            StoreKitTransactionOutcome(
                productID: "com.chapterflow.pro.monthly",
                result: .transientFailure(code: "entitlement_confirmation_unavailable")
            ),
            StoreKitTransactionOutcome(productID: "com.chapterflow.pro.annual", result: .unverified),
        ])
        await service.stop()
    }

    @Test("RestoreResult precedence: accepted wins; any retryable failure beats a rejection")
    func restorePrecedence() {
        let reply = AppleVerifyReply(
            transactionState: .active,
            entitlement: .init(plan: .pro, proStatus: "active", proSource: "apple", cancelAtPeriodEnd: false)
        )
        let accepted = StoreKitTransactionOutcome(productID: "m", result: .accepted(reply))
        let rejected = StoreKitTransactionOutcome(productID: "a", result: .rejected(.purchaseNotSupported))
        let transient = StoreKitTransactionOutcome(productID: "a", result: .transientFailure(code: "offline"))
        #expect(RestoreResult(outcomes: [rejected, accepted]) == .restored([reply]))
        #expect(RestoreResult(outcomes: [rejected, transient]) == .foundButNotConfirmed)
        #expect(RestoreResult(outcomes: [rejected]) == .needsHelp(.purchaseNotSupported))
        #expect(RestoreResult(outcomes: []) == .nothingToRestore)
    }
}
