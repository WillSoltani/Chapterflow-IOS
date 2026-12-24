import Foundation
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import PaywallFeature

// W2-PAYWALL stage 3: plan authority and the Subscription screen tell the truth.
//
// - EntitlementPlanAuthorityTests — CL-049, red-team target E (service half;
//   the Settings half is SettingsFeature's SettingsSubscriptionRowStateTests).
// - SubscriptionManagementUnknownStateTests — CL-049, red-team target D.
// - ProSourceUnknownTests — CL-120, red-team target M.
// - SubscriptionManagementLinkTests — CL-048, red-team target N.
// - SubscriptionNeedsHelpTests — CL-051 / CL-118, the Subscription-screen half of
//   red-team target J (the paywall half is PurchaseNeedsHelpStateTests).
//
// Entitlement answers are the deployed `GET /book/me/entitlements` bytes
// (`DeployedEntitlementBodies`: `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
// `app/app/api/book/me/entitlements/route.ts:39-61`).

private func decodedEntitlement(_ body: String) throws -> Entitlement {
    try JSONDecoder().decode(EntitlementResponse.self, from: Data(body.utf8)).entitlement
}

private func entitlement(plan: Entitlement.Plan, proSource: String?, proStatus: String? = "active") -> Entitlement {
    Entitlement(
        plan: plan,
        proStatus: proStatus,
        proSource: proSource,
        freeBookSlots: 1,
        unlockedBookIds: [],
        unlockedBooksCount: 0,
        remainingFreeStarts: 1,
        currentPeriodEnd: "2026-10-26T12:00:00.000Z",
        cancelAtPeriodEnd: false,
        licenseKey: nil,
        licenseExpiresAt: nil
    )
}

/// One value of every `SubscriptionDetailState` case. The switch has no
/// `default`, so a new case does not compile until it is listed here.
func everySubscriptionDetailState() -> [SubscriptionDetailState] {
    let date = Date(timeIntervalSince1970: 1_790_000_000)
    let states: [SubscriptionDetailState] = [
        .appleActive(productID: "com.chapterflow.pro.monthly", renewsAt: date),
        .applyCancelling(productID: "com.chapterflow.pro.monthly", expiresAt: date),
        .appleGracePeriod(productID: "com.chapterflow.pro.monthly", expiresAt: date),
        .appleBillingRetry(productID: "com.chapterflow.pro.monthly"),
        .appleExpired(productID: "com.chapterflow.pro.monthly"),
        .appleRevoked,
        .applePending,
        .stripeActive(renewsAt: date, cancelsAtPeriodEnd: false),
        .stripeActive(renewsAt: date, cancelsAtPeriodEnd: true),
        .stripePastDue(renewsAt: date),
        .licenseActive(key: "LIC-1", expiresAt: date),
        .giftActive(expiresAt: date),
        .adminOrOther(sourceName: "admin", expiresAt: date),
        .adminOrOther(sourceName: "flow_points", expiresAt: date),
        .adminOrOther(sourceName: "partner_deal", expiresAt: nil),
        .adminOrOther(sourceName: "", expiresAt: nil),
        .free,
        .unknown,
    ]
    for state in states {
        switch state {
        case .appleActive, .applyCancelling, .appleGracePeriod, .appleBillingRetry, .appleExpired,
             .appleRevoked, .applePending, .stripeActive, .stripePastDue, .licenseActive, .giftActive,
             .adminOrOther, .free, .unknown:
            continue
        }
    }
    return states
}

// MARK: - D. Unknown state

@Suite("Subscription screen — unknown plan (CL-049)")
@MainActor
struct SubscriptionManagementUnknownStateTests {

    @Test("the initial state with no seed is unknown, never .free, and renders no error yet")
    func initialStateIsUnknown() {
        let model = SubscriptionManagementModel(storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient())

        #expect(model.detailState == .unknown)
        #expect(model.detailState != .free)
        #expect(!model.detailState.isPro)
        #expect(model.errorMessage == nil)
        #expect(model.planStatusMessage == SubscriptionCopy.unknownPlanDetail)
        #expect(SubscriptionCopy.planLabel(model.detailState) == SubscriptionCopy.unknownPlanTitle)
    }

    @Test("a failed refresh with no honored cache stays unknown with a rendered message and retry")
    func failedRefreshWithoutSeedIsUnknown() async {
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let model = SubscriptionManagementModel(storeKitService: ScriptedStoreKitService(), apiClient: api)

        await model.refresh()

        #expect(model.detailState == .unknown)
        #expect(model.errorMessage == SubscriptionCopy.loadFailedMessage)
        #expect(model.planStatusMessage == SubscriptionCopy.loadFailedMessage)
        let strings = SubscriptionCopy.strings(for: model.detailState)
        #expect(strings.contains(SubscriptionCopy.retryLabel))
        for forbidden in ["Free", "ChapterFlow Free", "No active subscription"] {
            #expect(!strings.contains(forbidden), "unknown renders \(forbidden)")
        }
    }

    @Test("Retry after a failure loads the server's answer and clears the error")
    func retryLoadsTheAnswer() async {
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let model = SubscriptionManagementModel(storeKitService: ScriptedStoreKitService(), apiClient: api)
        await model.refresh()
        #expect(model.detailState == .unknown)

        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        await model.refresh()

        #expect(model.detailState == .free)
        #expect(model.errorMessage == nil)
        #expect(model.planStatusMessage == nil)
    }

    @Test("an honored cached PRO seeds the first frame, and a failed refresh keeps it with the error")
    func honoredProSeedsFirstFrame() async throws {
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let model = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(),
            apiClient: api,
            seed: try decodedEntitlement(DeployedEntitlementBodies.proApple)
        )

        #expect(model.detailState.isPro)
        #expect(model.detailState != .unknown)

        await model.refresh()

        #expect(model.detailState.isPro)
        #expect(model.errorMessage == SubscriptionCopy.loadFailedMessage)
        #expect(model.planStatusMessage == SubscriptionCopy.loadFailedMessage)
    }

    /// Production wiring, pinned at the source (`SessionCoordinator` needs a
    /// signed-in session graph to construct): the screen is seeded with the
    /// lease-honored entitlement and the account's rejection memory.
    @Test("the app's factory seeds the screen with the honored entitlement and rejection memory")
    func productionFactorySeedsTheScreen() throws {
        let coordinator = URL(fileURLWithPath: "\(#filePath)")
            .deletingLastPathComponent()   // PaywallFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // PaywallFeature
            .deletingLastPathComponent()   // Packages
            .appendingPathComponent("AppFeature/Sources/AppFeature/SessionCoordinator.swift")
        let source = try String(contentsOf: coordinator, encoding: .utf8)
        let start = try #require(source.range(of: "func makeSubscriptionManagementModel()"))
        let factory = String(source[start.lowerBound...].prefix(600))

        #expect(factory.contains("seed: graph.entitlementService.honoredEntitlement"))
        #expect(factory.contains("rejectionMemory: graph.entitlementService.rejectionMemory"))
    }

    @Test("an honored cached FREE seeds .free: the server said it")
    func honoredFreeSeedsFree() throws {
        let model = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(),
            apiClient: MockAPIClient(),
            seed: try decodedEntitlement(DeployedEntitlementBodies.free)
        )
        #expect(model.detailState == .free)
    }

    @Test("the seed EntitlementService hands over is the lease-honored one only")
    func seedFollowsTheLease() throws {
        let store = KeyValueStore(defaults: UserDefaults(suiteName: "cf.sub-seed.\(UUID().uuidString)") ?? .standard)
        let verified = Date(timeIntervalSince1970: 1_790_000_000)
        try store.set(try decodedEntitlement(DeployedEntitlementBodies.proApple), forKey: "com.chapterflow.entitlement.v1")
        EntitlementLeaseStore(store: store).save(EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified))

        let honored = EntitlementService(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(), store: store,
            now: { verified.addingTimeInterval(24 * 60 * 60) }
        )
        let seeded = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(), seed: honored.honoredEntitlement
        )
        #expect(seeded.detailState.isPro)

        let expired = EntitlementService(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(), store: store,
            now: { verified.addingTimeInterval(8 * 24 * 60 * 60) }
        )
        let unseeded = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(), seed: expired.honoredEntitlement
        )
        #expect(unseeded.detailState == .unknown)
    }
}

// MARK: - M. Unknown source

@Suite("Pro source — nil and unrecognised are unknown (CL-120)")
struct ProSourceUnknownTests {

    @Test("nil and unrecognised sources are unknown, never Apple", arguments: [nil, "partner_deal", "", "APPLE"] as [String?])
    func nilAndUnrecognisedAreUnknown(raw: String?) {
        let kind = ProSourceKind(rawSource: raw)
        #expect(kind == .unknown)
        #expect(!kind.isApple)
    }

    @Test("known sources keep their kinds and neutral names")
    func knownSourcesKeepNames() {
        #expect(ProSourceKind(rawSource: "apple") == .apple)
        #expect(ProSourceKind(rawSource: "stripe").displayName == "web subscription")
        #expect(ProSourceKind(rawSource: "license").displayName == "license")
        #expect(ProSourceKind(rawSource: "gift_code").displayName == "gift")
        #expect(ProSourceKind(rawSource: "flow_points").displayName == "Flow Points")
        #expect(ProSourceKind(rawSource: "admin").displayName == "admin grant")
        #expect(ProSourceKind.unknown.displayName == "ChapterFlow account")
    }

    @Test("computeState(PRO, nil source) is a non-Apple state with no App Store affordance", arguments: [
        PaywallFeature.SubscriptionStatus.unknown, .notSubscribed,
    ])
    func unknownSourceIsNotApple(skStatus: PaywallFeature.SubscriptionStatus) {
        let state = SubscriptionManagementModel.computeState(
            entitlement: entitlement(plan: .pro, proSource: nil),
            skStatus: skStatus
        )
        #expect(state == .adminOrOther(sourceName: "", expiresAt: SubscriptionManagementModel.parseDate("2026-10-26T12:00:00.000Z")))
        #expect(state.isPro)
        #expect(state.proSourceKind == .unknown)
        #expect(!state.proSourceKind.isApple)
        if case .appleActive = state { Issue.record("an unknown source became appleActive") }
        if case .applyCancelling = state { Issue.record("an unknown source became applyCancelling") }
        #expect(SubscriptionManagementLinks.webBillingURL(for: state) == nil)
        #expect(SubscriptionCopy.sourceLabel(state) == "ChapterFlow account")
        let strings = SubscriptionCopy.strings(for: state)
        #expect(!strings.contains { $0.contains("Apple") || $0.contains("App Store") })
    }

    @Test("an unrecognised raw source is never displayed raw")
    func unrecognisedSourceIsNotDisplayed() {
        let state = SubscriptionManagementModel.computeState(
            entitlement: entitlement(plan: .pro, proSource: "partner_deal"),
            skStatus: .notSubscribed
        )
        #expect(state.proSourceKind == .unknown)
        #expect(!SubscriptionCopy.strings(for: state).contains { $0.localizedCaseInsensitiveContains("partner") })
    }

    @Test("the paywall's already-Pro section offers the App Store manage action only for Apple")
    func paywallManageActionOnlyForApple() {
        // PaywallView.alreadyProSection shows "Manage Subscription — opens App Store"
        // exactly when `ProSourceKind(rawSource: model.proSource).isApple`.
        for raw in [nil, "partner_deal", "stripe", "license", "gift_code", "flow_points", "admin"] as [String?] {
            #expect(!ProSourceKind(rawSource: raw).isApple, "source \(String(describing: raw)) offered App Store manage")
        }
        #expect(ProSourceKind(rawSource: "apple").isApple)
    }
}

// MARK: - N. Web-billing link

@Suite("Subscription screen — web-billing link (CL-048)")
struct SubscriptionManagementLinkTests {

    @Test("only Stripe states expose the web-billing link, and it is the shared OD-21 constant")
    func onlyStripeGetsTheLink() {
        for state in everySubscriptionDetailState() {
            let url = SubscriptionManagementLinks.webBillingURL(for: state)
            switch state {
            case .stripeActive, .stripePastDue:
                #expect(url == ChapterFlowWebLinks.accountBilling, "\(state)")
                #expect(url?.absoluteString == "https://app.chapterflow.ca/account/billing")
            default:
                #expect(url == nil, "\(state) exposes a web link")
            }
        }
    }

    @Test("a server-confirmed Stripe Pro (deployed source value) reaches the link; license and gift do not")
    func serverSourcesRouteToTheLink() {
        let stripe = SubscriptionManagementModel.computeState(
            entitlement: entitlement(plan: .pro, proSource: "stripe"), skStatus: .notSubscribed
        )
        let pastDue = SubscriptionManagementModel.computeState(
            entitlement: entitlement(plan: .pro, proSource: "stripe", proStatus: "past_due"), skStatus: .notSubscribed
        )
        #expect(SubscriptionManagementLinks.webBillingURL(for: stripe) == ChapterFlowWebLinks.accountBilling)
        #expect(SubscriptionManagementLinks.webBillingURL(for: pastDue) == ChapterFlowWebLinks.accountBilling)
        for raw in ["license", "gift_code", "admin", "flow_points", "apple"] {
            let state = SubscriptionManagementModel.computeState(
                entitlement: entitlement(plan: .pro, proSource: raw), skStatus: .notSubscribed
            )
            #expect(SubscriptionManagementLinks.webBillingURL(for: state) == nil, "\(raw) exposes a web link")
        }
    }
}

// MARK: - J. Needs help on the Subscription screen

@Suite("Subscription screen — purchase needs help (CL-051, invariant 13)")
@MainActor
struct SubscriptionNeedsHelpTests {

    private func record(_ reason: PermanentRejectionReason, in memory: PermanentRejectionStore) {
        memory.record(PermanentRejection(
            originalTransactionID: 77,
            productID: "com.chapterflow.pro.monthly",
            reason: reason,
            serverCode: "product_not_allowed",
            recordedAt: Date(timeIntervalSince1970: 1_790_000_000)
        ))
    }

    @Test("a recorded rejection shows needs-help with the support URL constant; another account does not")
    func recordedRejectionIsVisible() {
        let fixture = AccountDefaultsFixture()
        record(.purchaseNotSupported, in: PermanentRejectionStore(store: fixture.store(account: "A")))

        let model = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(),
            rejectionMemory: PermanentRejectionStore(store: fixture.store(account: "A"))
        )
        #expect(model.needsHelp == PurchaseNeedsHelp(reason: .purchaseNotSupported))
        #expect(model.needsHelp?.supportURL == ChapterFlowWebLinks.support)

        let other = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(), apiClient: MockAPIClient(),
            rejectionMemory: PermanentRejectionStore(store: fixture.store(account: "B"))
        )
        #expect(other.needsHelp == nil)
    }

    @Test("it clears when the server confirms Pro, and a failed read never clears it")
    func clearsOnlyOnServerConfirmedPro() async {
        let fixture = AccountDefaultsFixture()
        let memory = PermanentRejectionStore(store: fixture.store(account: "A"))
        record(.familySharingUnsupported, in: memory)
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let model = SubscriptionManagementModel(
            storeKitService: ScriptedStoreKitService(), apiClient: api, rejectionMemory: memory
        )

        await model.refresh()
        #expect(model.needsHelp == PurchaseNeedsHelp(reason: .familySharingUnsupported))

        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        await model.refresh()
        #expect(model.needsHelp != nil)

        await stubEntitlements(api, body: DeployedEntitlementBodies.proApple)
        await model.refresh()
        #expect(model.needsHelp == nil)
        #expect(memory.rejections.count == 1 && memory.unresolvedRejections.isEmpty)
    }
}

// MARK: - E. Plan authority

/// CL-049 (PLAN-UNKNOWN), red-team target E: `EntitlementService.planAuthority`
/// is what the server said about the plan, for display. No answer, a failed
/// answer with nothing honored, and an expired CF2-019 lease are all `.unknown`,
/// never `.free` (invariants 6-7). Gating (`isPro`) is unchanged (invariant 8).
///
/// Server answers are the deployed `GET /book/me/entitlements` bytes
/// (`DeployedEntitlementBodies`: `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/me/entitlements/route.ts:39-61`).
///
/// These cases also carry the properties the deleted free-start gate pinned
/// (CL-121, invariant 26): the server's free-start count, "local StoreKit never
/// creates a start", and "a cached FREE is honored on the first frame within the
/// lease" survive here through `planAuthority`.
@MainActor
@Suite("EntitlementService — plan authority (CL-049)")
struct EntitlementPlanAuthorityTests {

    private static let cacheKey = "com.chapterflow.entitlement.v1"
    private static let verified = Date(timeIntervalSince1970: 1_790_000_000)
    private static let day: TimeInterval = 24 * 60 * 60

    private func freshStore() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: "cf.plan-authority.\(UUID().uuidString)") ?? .standard)
    }

    /// A deployed-shape FREE body with the given server free-start count.
    private static func freeBody(remainingFreeStarts: Int) -> String {
        DeployedEntitlementBodies.free.replacingOccurrences(
            of: #""remainingFreeStarts":1"#,
            with: #""remainingFreeStarts":\#(remainingFreeStarts)"#
        )
    }

    private static let proPastDueBody = DeployedEntitlementBodies.proApple
        .replacingOccurrences(of: #""proStatus":"active""#, with: #""proStatus":"past_due""#)
        .replacingOccurrences(of: #""proSource":"apple""#, with: #""proSource":"stripe""#)

    private func entitlement(_ body: String) throws -> Entitlement {
        try JSONDecoder().decode(EntitlementResponse.self, from: Data(body.utf8)).entitlement
    }

    /// Seeds the account's cache and lease the way a previous session left them.
    private func seed(_ store: KeyValueStore, body: String, verifiedAt: Date?) throws {
        try store.set(try entitlement(body), forKey: Self.cacheKey)
        if let verifiedAt {
            EntitlementLeaseStore(store: store).save(
                EntitlementLeaseRecord(lastVerifiedAt: verifiedAt, highWaterMark: verifiedAt)
            )
        }
    }

    private func makeService(
        store: KeyValueStore,
        api: MockAPIClient = MockAPIClient(),
        storeKit: any StoreKitServicing = ScriptedStoreKitService(),
        now: Date = EntitlementPlanAuthorityTests.verified
    ) -> EntitlementService {
        EntitlementService(storeKitService: storeKit, apiClient: api, store: store, now: { now })
    }

    // MARK: - No answer

    @Test("no cache and no answer → unknown, not free")
    func noCacheNoAnswerIsUnknown() {
        let service = makeService(store: freshStore())
        #expect(service.planAuthority == .unknown)
        #expect(service.honoredEntitlement == nil)
        #expect(!service.isPro)
    }

    @Test("a failed fetch with nothing cached keeps unknown")
    func failedFetchKeepsUnknown() async {
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let service = makeService(store: freshStore(), api: api)

        await service.refresh()

        #expect(service.planAuthority == .unknown)
        #expect(!service.isPro)
    }

    // MARK: - Server answers

    @Test("the server's FREE carries its free-start count", arguments: [0, 1, 3])
    func serverFreeCarriesStarts(remainingFreeStarts: Int) async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: Self.freeBody(remainingFreeStarts: remainingFreeStarts))
        let service = makeService(store: freshStore(), api: api)

        await service.refresh()

        #expect(service.planAuthority == .free(remainingFreeStarts: remainingFreeStarts))
        #expect(!service.isPro)
    }

    /// Settings offers Upgrade only for a confirmed FREE, so a flaw in the
    /// paywall object beside the plan must not leave the plan unconfirmed.
    @Test("a FREE reply with an incomplete paywall object is still the server's FREE", arguments: [
        #"{"price":"$7.99","pricingTiers":[]}"#,
        #"{"price":"$7.99","pricingTiers":[],"benefits":null}"#,
        #"{"price":null,"pricingTiers":[null],"benefits":["Read every book",null]}"#,
        "{}",
        "[]"
    ])
    func incompletePaywallKeepsTheFreePlan(paywall: String) async throws {
        let whole = Self.freeBody(remainingFreeStarts: 2)
        let start = try #require(whole.range(of: #""paywall":"#)?.upperBound)
        let api = MockAPIClient()
        await stubEntitlements(api, body: whole[..<start] + paywall + "}")
        let service = makeService(store: freshStore(), api: api)

        await service.refresh()

        #expect(service.planAuthority == .free(remainingFreeStarts: 2))
    }

    @Test("the server's active PRO is pro(isActive: true) and gates as Pro")
    func serverActivePro() async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.proApple)
        let service = makeService(store: freshStore(), api: api)

        await service.refresh()

        #expect(service.planAuthority == .pro(isActive: true))
        #expect(service.isPro)
    }

    @Test("a past-due PRO is still the server's PRO for display, but never gates as Pro")
    func pastDueProIsNotFree() async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: Self.proPastDueBody)
        let service = makeService(store: freshStore(), api: api)

        await service.refresh()

        #expect(service.planAuthority == .pro(isActive: false))
        #expect(!service.isPro)
    }

    @Test("a local StoreKit subscription never turns a server FREE into Pro or a start")
    func localStoreKitNeverGrants() async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: Self.freeBody(remainingFreeStarts: 0))
        let storeKit = ScriptedStoreKitService()
        await storeKit.setStatus(.subscribed(productID: "com.chapterflow.pro.monthly", expirationDate: nil))
        let service = makeService(store: freshStore(), api: api, storeKit: storeKit)

        await service.refresh()

        #expect(service.planAuthority == .free(remainingFreeStarts: 0))
        #expect(!service.isPro)
        #expect(service.isAwaitingBackendVerification)
    }

    // MARK: - Cached answers and the lease (invariant 7)

    @Test("a cached FREE within the lease is the first frame's answer, with no network")
    func cachedFreeWithinLeaseSeedsFirstFrame() throws {
        let store = freshStore()
        try seed(store, body: Self.freeBody(remainingFreeStarts: 2), verifiedAt: Self.verified)

        let service = makeService(store: store, now: Self.verified.addingTimeInterval(2 * Self.day))

        #expect(service.planAuthority == .free(remainingFreeStarts: 2))
        #expect(service.honoredEntitlement?.plan == .free)
    }

    @Test("a cached PRO within the lease is pro on the first frame (no Free flash offline)")
    func cachedProWithinLeaseSeedsFirstFrame() throws {
        let store = freshStore()
        try seed(store, body: DeployedEntitlementBodies.proApple, verifiedAt: Self.verified)

        let service = makeService(store: store, now: Self.verified.addingTimeInterval(3 * Self.day))

        #expect(service.planAuthority == .pro(isActive: true))
        #expect(service.isPro)
        #expect(service.honoredEntitlement?.plan == .pro)
    }

    @Test("an expired lease → unknown, never free", arguments: [true, false])
    func expiredLeaseIsUnknown(cachedPro: Bool) throws {
        let store = freshStore()
        let body = cachedPro ? DeployedEntitlementBodies.proApple : Self.freeBody(remainingFreeStarts: 2)
        try seed(store, body: body, verifiedAt: Self.verified)

        let service = makeService(store: store, now: Self.verified.addingTimeInterval(8 * Self.day))

        #expect(service.planAuthority == .unknown)
        #expect(service.honoredEntitlement == nil)
        #expect(!service.isPro)
    }

    @Test("a cached answer with no lease record is unknown (fail closed)")
    func missingLeaseIsUnknown() throws {
        let store = freshStore()
        try seed(store, body: Self.freeBody(remainingFreeStarts: 2), verifiedAt: nil)

        let service = makeService(store: store)

        #expect(service.planAuthority == .unknown)
    }

    @Test("a failed refresh keeps the honored cached answer; it does not flip to unknown")
    func failedRefreshKeepsHonoredAnswer() async throws {
        let store = freshStore()
        try seed(store, body: DeployedEntitlementBodies.proApple, verifiedAt: Self.verified)
        let api = MockAPIClient()
        await stubEntitlements(api, failure: .offline)
        let service = makeService(store: store, api: api, now: Self.verified.addingTimeInterval(Self.day))

        await service.refresh()

        #expect(service.planAuthority == .pro(isActive: true))
    }

    @Test("stopping the session returns to unknown")
    func stopReturnsToUnknown() async {
        let api = MockAPIClient()
        await stubEntitlements(api, body: DeployedEntitlementBodies.free)
        let service = makeService(store: freshStore(), api: api)
        await service.refresh()
        #expect(service.planAuthority == .free(remainingFreeStarts: 1))

        await service.stop()

        #expect(service.planAuthority == .unknown)
    }
}
