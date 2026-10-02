import Foundation
import Testing
import CoreKit
import Networking
import Persistence
@testable import PaywallFeature

/// CL-051 (REJECTED), red-team target I: after a permanent rejection the automatic
/// paths (`verifyCurrentEntitlements`, the `Transaction.updates` listener, and
/// `EntitlementService.refresh`, which reconciles through `verifyCurrentEntitlements`)
/// never post that transaction again. The memory lives in the account-scoped
/// `KeyValueStore`, survives relaunch, and is invisible to another account.
@Suite("Permanent rejection memory (CL-051)")
@MainActor
struct PermanentRejectionMemoryTests {

    @Test("after a product_not_allowed verdict, two automatic passes POST 0 more times and never finish")
    func permanentRejectionStopsAutomaticReposts() async throws {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("product_not_allowed"))
        let finishes = FinishCounter()
        let source = CandidateSource([verifiedCandidate(transactionID: 100, finishes: finishes)])
        let service = makeVerdictService(api: api, source: source, memory: memory)

        let first = try await service.verifyCurrentEntitlements()
        #expect(first.map(\.result) == [.rejected(.purchaseNotSupported)])
        #expect(await verifyPostCount(api) == 1)
        #expect(memory.rejections.map(\.reason) == [.purchaseNotSupported])
        #expect(memory.rejections.first?.serverCode == "product_not_allowed")

        let second = try await service.verifyCurrentEntitlements()
        let third = try await service.verifyCurrentEntitlements()
        #expect(second.map(\.result) == [.skippedPreviouslyRejected(.purchaseNotSupported)])
        #expect(third.map(\.result) == [.skippedPreviouslyRejected(.purchaseNotSupported)])

        // The listener path is automatic too, and so is a renewal of the same
        // subscription (new transaction id, same original id).
        let listener = await service.processTransactionUpdate(
            candidate: verifiedCandidate(transactionID: 101, originalTransactionID: 100, finishes: finishes)
        )
        #expect(listener?.result == .skippedPreviouslyRejected(.purchaseNotSupported))

        #expect(await verifyPostCount(api) == 1)
        #expect(await finishes.calls == 0)
        #expect(await service.entitlementChangeCountForTesting == 0)
        await service.stop()
    }

    @Test("a transient failure is retried by the next automatic pass and never remembered")
    func transientFailureIsRetried() async throws {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("apple_verification_unavailable"))
        let finishes = FinishCounter()
        let source = CandidateSource([verifiedCandidate(transactionID: 200, finishes: finishes)])
        let service = makeVerdictService(api: api, source: source, memory: memory)

        let first = try await service.verifyCurrentEntitlements()
        #expect(first.map(\.result) == [.transientFailure(code: "apple_verification_unavailable")])
        let second = try await service.verifyCurrentEntitlements()
        #expect(second.map(\.result) == [.transientFailure(code: "apple_verification_unavailable")])

        #expect(await verifyPostCount(api) == 2)
        #expect(memory.rejections.isEmpty)
        #expect(await finishes.calls == 0)
        await service.stop()
    }

    @Test("an account-state failure is reported, not remembered")
    func accountStateFailureIsNotRemembered() async throws {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        let api = MockAPIClient()
        await stubVerify(api, failure: .reauthRequired)
        let finishes = FinishCounter()
        let source = CandidateSource([verifiedCandidate(transactionID: 250, finishes: finishes)])
        let service = makeVerdictService(api: api, source: source, memory: memory)

        let outcomes = try await service.verifyCurrentEntitlements()
        #expect(outcomes.map(\.result) == [.accountStateFailure(code: "reauth_required")])
        #expect(memory.rejections.isEmpty)
        await service.stop()
    }

    @Test("the memory is empty for a second account on the same device")
    func memoryIsAccountScoped() async throws {
        let fixture = AccountDefaultsFixture()
        let memoryA = PermanentRejectionStore(store: fixture.store(account: "A"))
        let apiA = MockAPIClient()
        await stubVerify(apiA, failure: serverError("transaction_already_claimed"))
        let finishes = FinishCounter()
        let candidate = verifiedCandidate(transactionID: 300, finishes: finishes)
        let serviceA = makeVerdictService(api: apiA, source: CandidateSource([candidate]), memory: memoryA)
        _ = try await serviceA.verifyCurrentEntitlements()
        #expect(memoryA.rejections.count == 1)

        // Account B owns the same Apple purchase legitimately: its memory is empty and
        // its automatic pass posts the transaction.
        let memoryB = PermanentRejectionStore(store: fixture.store(account: "B"))
        #expect(memoryB.rejections.isEmpty)
        let apiB = MockAPIClient()
        await stubVerify(apiB, body: DeployedAppleVerifyBodies.active)
        let serviceB = makeVerdictService(api: apiB, source: CandidateSource([candidate]), memory: memoryB)
        let outcomes = try await serviceB.verifyCurrentEntitlements()
        #expect(await verifyPostCount(apiB) == 1)
        guard case .accepted = outcomes.first?.result else {
            Issue.record("expected account B's transaction to be accepted, got \(outcomes)")
            return
        }
        // A's record is untouched by B's acceptance.
        #expect(PermanentRejectionStore(store: fixture.store(account: "A")).rejections.count == 1)
        await serviceA.stop()
        await serviceB.stop()
    }

    @Test("the memory survives relaunch via the same account store; an explicit restore retries once")
    func memorySurvivesRelaunch() async throws {
        let fixture = AccountDefaultsFixture()
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("account_token_mismatch"))
        let finishes = FinishCounter()
        let source = CandidateSource([verifiedCandidate(transactionID: 400, finishes: finishes)])

        let firstLaunch = makeVerdictService(
            api: api, source: source, memory: PermanentRejectionStore(store: fixture.store(account: "A"))
        )
        _ = try await firstLaunch.verifyCurrentEntitlements()
        await firstLaunch.stop()
        #expect(await verifyPostCount(api) == 1)

        // Relaunch: a new memory and a new service over the same account store.
        let relaunchedMemory = PermanentRejectionStore(store: fixture.store(account: "A"))
        #expect(relaunchedMemory.rejections.map(\.reason) == [.linkedToAnotherAccount])
        let relaunched = makeVerdictService(api: api, source: source, memory: relaunchedMemory)
        let automatic = try await relaunched.verifyCurrentEntitlements()
        #expect(automatic.map(\.result) == [.skippedPreviouslyRejected(.linkedToAnotherAccount)])
        #expect(await verifyPostCount(api) == 1)

        // An explicit Restore may retry once, and reports what this attempt verified.
        let restore = try await relaunched.restorePurchases()
        #expect(restore == .needsHelp(.linkedToAnotherAccount))
        #expect(await verifyPostCount(api) == 2)
        #expect(await finishes.calls == 0)
        await relaunched.stop()
    }

    @Test("a later server acceptance clears the remembered rejection")
    func acceptanceClearsTheMemory() async throws {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("product_not_allowed"))
        let finishes = FinishCounter()
        let source = CandidateSource([verifiedCandidate(transactionID: 500, finishes: finishes)])
        let service = makeVerdictService(api: api, source: source, memory: memory)
        _ = try await service.verifyCurrentEntitlements()
        #expect(memory.rejections.count == 1)

        await stubVerify(api, body: DeployedAppleVerifyBodies.active)
        let restore = try await service.restorePurchases()
        guard case .restored(let replies) = restore else {
            Issue.record("expected .restored, got \(restore)")
            return
        }
        #expect(replies.map(\.confirmsPro) == [true])
        #expect(memory.rejections.isEmpty)
        #expect(PermanentRejectionStore(store: fixture.store(account: "A")).rejections.isEmpty)
        #expect(await finishes.calls == 1)
        await service.stop()
    }

    @Test("EntitlementService hands its account-scoped store to the StoreKit service, keeping earlier records")
    func entitlementServiceAdoptsTheAccountStore() async throws {
        let fixture = AccountDefaultsFixture()
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("product_not_allowed"))
        let finishes = FinishCounter()
        let source = CandidateSource([verifiedCandidate(transactionID: 600, finishes: finishes)])
        // No memory handed to the StoreKit service: it starts instance-local.
        let service = makeVerdictService(api: api, source: source)
        _ = try await service.verifyCurrentEntitlements()

        let entitlementService = EntitlementService(
            storeKitService: service,
            apiClient: MockAPIClient(),
            storeKitConfig: verdictTestConfig,
            store: fixture.store(account: "A")
        )
        // The early record was carried into the account store and persisted.
        #expect(entitlementService.rejectionMemory.rejections.map(\.reason) == [.purchaseNotSupported])
        #expect(PermanentRejectionStore(store: fixture.store(account: "A")).rejections.count == 1)
        let adopted = await service.rejectionMemory
        #expect(adopted === entitlementService.rejectionMemory)

        _ = try await service.verifyCurrentEntitlements()
        #expect(await verifyPostCount(api) == 1)
        await entitlementService.stop()
    }

    @Test("a server-confirmed Pro hides needs-help but keeps the record: automatic passes POST 0 more, hidden after relaunch")
    func serverConfirmedProResolvesWithoutForgetting() async throws {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("product_not_allowed"))
        let finishes = FinishCounter()
        let source = CandidateSource([verifiedCandidate(transactionID: 700, finishes: finishes)])
        let service = makeVerdictService(api: api, source: source, memory: memory)
        _ = try await service.verifyCurrentEntitlements()
        #expect(await verifyPostCount(api) == 1)

        // Support grants Pro (or the account has web Pro): the paywall read and the
        // Subscription screen refresh both see a server-confirmed Pro.
        let entitlementAPI = MockAPIClient()
        await stubEntitlements(entitlementAPI, body: DeployedEntitlementBodies.proApple)
        let paywall = PaywallModel(
            storeKitService: ScriptedStoreKitService(), apiClient: entitlementAPI, rejectionMemory: memory
        )
        #expect(paywall.needsHelp == PurchaseNeedsHelp(reason: .purchaseNotSupported))
        await paywall.refreshEntitlement()
        #expect(paywall.needsHelp == nil)
        let subscription = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(), apiClient: entitlementAPI, rejectionMemory: memory
        )
        await subscription.refresh()
        #expect(subscription.needsHelp == nil)

        // Two automatic passes and a listener delivery still never post it again.
        let second = try await service.verifyCurrentEntitlements()
        let third = try await service.verifyCurrentEntitlements()
        #expect(second.map(\.result) == [.skippedPreviouslyRejected(.purchaseNotSupported)])
        #expect(third.map(\.result) == [.skippedPreviouslyRejected(.purchaseNotSupported)])
        let listener = await service.processTransactionUpdate(
            candidate: verifiedCandidate(transactionID: 701, originalTransactionID: 700, finishes: finishes)
        )
        #expect(listener?.result == .skippedPreviouslyRejected(.purchaseNotSupported))
        #expect(await verifyPostCount(api) == 1)
        #expect(await finishes.calls == 0)
        await service.stop()

        // Relaunch: the record is still there (still skipped), and needs-help stays
        // hidden on both surfaces until a new rejection is recorded.
        let relaunchedMemory = PermanentRejectionStore(store: fixture.store(account: "A"))
        #expect(relaunchedMemory.rejection(forOriginalTransactionID: 700)?.reason == .purchaseNotSupported)
        #expect(relaunchedMemory.unresolvedRejections.isEmpty)
        let relaunchedService = makeVerdictService(api: api, source: source, memory: relaunchedMemory)
        let afterRelaunch = try await relaunchedService.verifyCurrentEntitlements()
        #expect(afterRelaunch.map(\.result) == [.skippedPreviouslyRejected(.purchaseNotSupported)])
        #expect(await verifyPostCount(api) == 1)
        await relaunchedService.stop()
        let relaunchedPaywall = PaywallModel(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(), rejectionMemory: relaunchedMemory
        )
        #expect(relaunchedPaywall.needsHelp == nil)
        let relaunchedSubscription = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(), rejectionMemory: relaunchedMemory
        )
        #expect(relaunchedSubscription.needsHelp == nil)
    }

    @Test("a different transaction rejected after the resolution shows needs-help again")
    func resolutionDoesNotHideLaterRejections() {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        memory.record(PermanentRejection(
            originalTransactionID: 800, productID: "com.chapterflow.pro.monthly",
            reason: .purchaseNotSupported, serverCode: "product_not_allowed", recordedAt: at
        ))
        memory.resolveAll(at: at.addingTimeInterval(60))
        // Re-recording the resolved transaction (as a family-shared pass would) keeps it resolved.
        memory.record(PermanentRejection(
            originalTransactionID: 800, productID: "com.chapterflow.pro.monthly",
            reason: .purchaseNotSupported, serverCode: "product_not_allowed", recordedAt: at.addingTimeInterval(120)
        ))
        #expect(memory.unresolvedRejections.isEmpty)

        memory.record(PermanentRejection(
            originalTransactionID: 801, productID: "com.chapterflow.pro.annual",
            reason: .linkedToAnotherAccount, serverCode: "account_token_mismatch", recordedAt: at.addingTimeInterval(180)
        ))
        let relaunched = PaywallModel(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(),
            rejectionMemory: PermanentRejectionStore(store: fixture.store(account: "A"))
        )
        #expect(relaunched.needsHelp == PurchaseNeedsHelp(reason: .linkedToAnotherAccount))
        #expect(PermanentRejectionStore(store: fixture.store(account: "A")).rejections.count == 2)
    }
}
