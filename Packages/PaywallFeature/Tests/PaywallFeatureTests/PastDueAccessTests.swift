import Foundation
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import PaywallFeature

/// A subscriber whose renewal failed keeps `plan: "PRO"` with
/// `proStatus: "past_due"` while the provider retries the card: Stripe past due,
/// or Apple's billing grace period with `currentPeriodEnd` at the end of the grace
/// (`apple-notification-core.ts` `DID_FAIL_TO_RENEW`). Every server gate reads the
/// plan alone, so the app must not withdraw Pro or sell it a second time, and must
/// not post the expired transaction, which would make the server end the grace.
@MainActor
@Suite("Past-due Pro keeps its access")
struct PastDueAccessTests {

    private static func body(status: String, source: String) -> String {
        DeployedEntitlementBodies.proApple
            .replacingOccurrences(of: #""proStatus":"active""#, with: #""proStatus":"\#(status)""#)
            .replacingOccurrences(of: #""proSource":"apple""#, with: #""proSource":"\#(source)""#)
    }

    private static func entitlement(status: String?, source: String, periodEnd: Date? = nil) -> Entitlement {
        Entitlement(
            plan: .pro, proStatus: status, proSource: source,
            freeBookSlots: 0, unlockedBookIds: [], unlockedBooksCount: 0, remainingFreeStarts: 0,
            currentPeriodEnd: periodEnd.map { ISO8601DateFormatter().string(from: $0) },
            cancelAtPeriodEnd: nil, licenseKey: nil, licenseExpiresAt: nil
        )
    }

    private func freshStore() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: "cf.past-due.\(UUID().uuidString)") ?? .standard)
    }

    // MARK: - Access

    /// Only a failed payment leaves the reader something to do. A complimentary
    /// Pro is stored without a status, which the server sends as `inactive`.
    @Test("the entitlement service gates on the server's plan and flags only a failed payment", arguments: [
        ("past_due", "stripe", false), ("past_due", "apple", false),
        ("inactive", "admin", true), ("some_future_status", "stripe", true),
    ])
    func serviceKeepsPro(status: String, source: String, isActive: Bool) async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: Self.body(status: status, source: source))
        let service = EntitlementService(storeKitService: ScriptedStoreKitService(), apiClient: api, store: freshStore())

        await service.refresh()

        #expect(service.isPro)
        #expect(service.planAuthority == .pro(isActive: isActive))
        #expect(!service.isAwaitingBackendVerification)
    }

    @Test("the paywall does not sell to a past-due subscriber", arguments: ["stripe", "apple"])
    func paywallDoesNotSell(source: String) async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: Self.body(status: "past_due", source: source))
        let model = PaywallModel(storeKitService: ScriptedStoreKitService(), apiClient: api)

        await model.refreshEntitlement()

        #expect(model.subscriptionStatus.isPro)
        #expect(model.proSource == source)
    }

    @Test("a past-due Pro does not confirm a new purchase", arguments: [false, true])
    func pastDueDoesNotConfirmAPurchase(checkAgain: Bool) async throws {
        let api = MockAPIClient()
        await stubEntitlements(api, body: Self.body(status: "past_due", source: "stripe"))
        let model = PaywallModel(storeKitService: ScriptedStoreKitService(), apiClient: api)
        let reply = try verifyReply(
            DeployedAppleVerifyBodies.expiredKeepsStripePro
                .replacingOccurrences(of: #""proStatus":"active""#, with: #""proStatus":"past_due""#)
        )
        #expect(!reply.confirmsPro)

        await model.runPurchase(productID: "com.chapterflow.pro.monthly") { .purchased(reply) }
        if checkAgain { await model.checkPurchaseConfirmation() }

        #expect(model.purchaseState == .awaitingConfirmation)
    }

    // MARK: - Subscription screen

    @Test("Apple grace is shown as grace before StoreKit has answered", arguments: [
        PaywallFeature.SubscriptionStatus.unknown, .notSubscribed,
    ])
    func appleGraceKeepsItsNotice(skStatus: PaywallFeature.SubscriptionStatus) {
        let graceEnd = Date(timeIntervalSince1970: 1_800_000_000)
        let state = SubscriptionManagementModel.computeState(
            entitlement: Self.entitlement(status: "past_due", source: "apple", periodEnd: graceEnd),
            skStatus: skStatus
        )
        #expect(state == .appleGracePeriod(productID: "", expiresAt: graceEnd))
        #expect(state.requiresBillingAttention)
    }

    /// StoreKit's date is the failed renewal's, already past during the grace.
    @Test("the grace end is the server's date, never StoreKit's", arguments: [true, false])
    func graceEndIsTheServersDate(serverKnowsOfTheFailure: Bool) {
        let failedRenewal = Date(timeIntervalSince1970: 1_799_000_000)
        let graceEnd = Date(timeIntervalSince1970: 1_800_000_000)
        let state = SubscriptionManagementModel.computeState(
            entitlement: Self.entitlement(
                status: serverKnowsOfTheFailure ? "past_due" : "active", source: "apple",
                periodEnd: serverKnowsOfTheFailure ? graceEnd : failedRenewal
            ),
            skStatus: .inGracePeriod(productID: monthly, expirationDate: failedRenewal)
        )
        #expect(state == .appleGracePeriod(productID: monthly, expiresAt: serverKnowsOfTheFailure ? graceEnd : nil))
    }

    /// The server's date is a period end. It says neither when billing stopped
    /// nor when access ends, so the screen has no date to show.
    @Test("a past-due web subscription shows no dated details")
    func pastDueWebSubscriptionHasNoDetails() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(!SubscriptionDetailState.stripePastDue(renewsAt: date).hasDetails)
        #expect(SubscriptionDetailState.stripeActive(renewsAt: date, cancelsAtPeriodEnd: false).hasDetails)
        #expect(!SubscriptionDetailState.free.hasDetails)
        #expect(!SubscriptionDetailState.unknown.hasDetails)
    }

    // MARK: - Expired transactions

    private let monthly = "com.chapterflow.pro.monthly"

    private func reconcile(_ backend: Entitlement, storeKitExpiry: Date?, periodEnd: Date?) -> EntitlementReconciler.Action {
        EntitlementReconciler().reconcile(
            backend: backend,
            storeKitActiveProductIds: [monthly],
            storeKitLatestExpiryDate: storeKitExpiry,
            backendPeriodEndDate: periodEnd,
            knownAppleProductIds: [monthly]
        )
    }

    @Test("Apple grace on both sides needs no verify; a recovered payment does")
    func reconcilerInGrace() {
        let graceEnd = Date(timeIntervalSinceNow: 86_400 * 10)
        let backend = Self.entitlement(status: "past_due", source: "apple", periodEnd: graceEnd)

        #expect(reconcile(backend, storeKitExpiry: Date(timeIntervalSinceNow: -86_400), periodEnd: graceEnd) == .useBackend)
        #expect(
            reconcile(backend, storeKitExpiry: Date(timeIntervalSinceNow: 86_400 * 29), periodEnd: graceEnd)
                == .triggerAppleVerify(productIds: [monthly])
        )
    }

    @Test("neither the automatic pass nor Restore posts an expired transaction")
    func expiredTransactionIsNotPosted() async throws {
        let api = MockAPIClient()
        await stubVerify(api, body: DeployedAppleVerifyBodies.expiredClosedRecord)
        let finishes = FinishCounter()
        let source = CandidateSource([
            verifiedCandidate(
                transactionID: 900, expirationDate: Date(timeIntervalSinceNow: -86_400), finishes: finishes
            ),
        ])
        let service = makeVerdictService(api: api, source: source)

        let automatic = try await service.verifyCurrentEntitlements()
        #expect(automatic.map(\.result) == [.transientFailure(code: "transaction_expired")])
        #expect(try await service.restorePurchases() == .foundButNotConfirmed)

        #expect(await verifyPostCount(api) == 0)
        #expect(await finishes.calls == 0)
        await service.stop()
    }

    @Test("a current transaction is still posted")
    func currentTransactionIsPosted() async throws {
        let api = MockAPIClient()
        await stubVerify(api, body: DeployedAppleVerifyBodies.active)
        let source = CandidateSource([
            verifiedCandidate(
                transactionID: 901, expirationDate: Date(timeIntervalSinceNow: 86_400), finishes: FinishCounter()
            ),
        ])
        let service = makeVerdictService(api: api, source: source)

        _ = try await service.verifyCurrentEntitlements()

        #expect(await verifyPostCount(api) == 1)
        await service.stop()
    }
}
