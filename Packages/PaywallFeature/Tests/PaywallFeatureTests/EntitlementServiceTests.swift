import Testing
import Foundation
import StoreKit
import CoreKit
import Models
import Networking
import Persistence
@testable import PaywallFeature

// StoreKit 18.4+ adds `SubscriptionStatus` as a typealias — disambiguate.
private typealias SubscriptionStatus = PaywallFeature.SubscriptionStatus

// MARK: - Stub StoreKit service

private actor StubSKService: StoreKitServicing {
    nonisolated let entitlementChanges: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let status: SubscriptionStatus
    private let shouldThrow: Bool

    init(
        isPro: Bool = false,
        status: SubscriptionStatus? = nil,
        shouldThrow: Bool = false
    ) {
        self.status = status ?? (isPro
            ? .subscribed(productID: "com.cf.annual", expirationDate: nil)
            : .notSubscribed)
        self.shouldThrow = shouldThrow
        var cont: AsyncStream<Void>.Continuation!
        entitlementChanges = AsyncStream { cont = $0 }
        continuation = cont
    }

    func yieldEntitlementChange() { continuation.yield(()) }

    func loadProducts() async throws -> [Product] { [] }
    func purchase(_ product: Product) async throws -> PurchaseResult { .userCancelled }
    func restorePurchases() async throws -> RestoreResult { .nothingToRestore }
    func verifyCurrentEntitlements() async throws -> [StoreKitTransactionOutcome] { [] }
    func currentSubscriptionStatus() async throws -> SubscriptionStatus {
        if shouldThrow { throw AppError.offline }
        return status
    }
    func currentTransactionID() async -> UInt64? { nil }
}

// MARK: - Helpers

private func makeEntitlement(
    plan: Entitlement.Plan = .free,
    proStatus: String? = nil,
    remainingFreeStarts: Int = 0,
    freeBookSlots: Int = 0,
    unlockedBookIds: [String] = []
) -> Entitlement {
    Entitlement(
        plan: plan,
        proStatus: proStatus,
        proSource: plan == .pro ? "apple" : nil,
        freeBookSlots: freeBookSlots,
        unlockedBookIds: unlockedBookIds,
        unlockedBooksCount: unlockedBookIds.count,
        remainingFreeStarts: remainingFreeStarts,
        currentPeriodEnd: nil,
        cancelAtPeriodEnd: nil,
        licenseKey: nil,
        licenseExpiresAt: nil
    )
}

private func freshStore() -> KeyValueStore {
    KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
}

private struct SUTFixture {
    let service: EntitlementService
    let storeKit: StubSKService
    let apiClient: MockAPIClient
}

@MainActor
private func makeSUT(
    entitlement: Entitlement? = nil,
    storeKitIsPro: Bool = false,
    storeKitStatus: SubscriptionStatus? = nil,
    storeKitShouldThrow: Bool = false,
    networkShouldFail: Bool = false,
    store: KeyValueStore? = nil
) async throws -> SUTFixture {
    let mockClient = MockAPIClient()
    if networkShouldFail {
        await mockClient.setDefault(.failure(.offline))
    } else if let e = entitlement {
        try await mockClient.setStub(
            EntitlementResponse(entitlement: e, paywall: nil),
            for: "/book/me/entitlements"
        )
    }
    let storeKit = StubSKService(
        isPro: storeKitIsPro,
        status: storeKitStatus,
        shouldThrow: storeKitShouldThrow
    )
    let kvStore = store ?? freshStore()
    let sut = EntitlementService(storeKitService: storeKit, apiClient: mockClient, store: kvStore)
    return SUTFixture(service: sut, storeKit: storeKit, apiClient: mockClient)
}

// MARK: - isPro tests

@Suite("EntitlementService — isPro")
@MainActor
struct EntitlementServiceIsProTests {

    @Test("false — free plan, no StoreKit subscription")
    func isProFree() async throws {
        let fixture = try await makeSUT(
            entitlement: makeEntitlement(plan: .free)
        )
        await fixture.service.refresh()
        #expect(!fixture.service.isPro)
    }

    @Test("true — backend active Pro remains authoritative with local status unknown")
    func isProBackendActive() async throws {
        let fixture = try await makeSUT(
            entitlement: makeEntitlement(plan: .pro, proStatus: "active"),
            storeKitStatus: .unknown
        )
        await fixture.service.refresh()
        #expect(fixture.service.isPro)
        #expect(!fixture.service.isAwaitingBackendVerification)
    }

    @Test("true — Pro plan with proStatus past_due, as every server gate has it")
    func isProPastDue() async throws {
        let fixture = try await makeSUT(
            entitlement: makeEntitlement(plan: .pro, proStatus: "past_due")
        )
        await fixture.service.refresh()
        #expect(fixture.service.isPro)
    }

    @Test("true — Pro plan without a proStatus")
    func isProNilStatus() async throws {
        let fixture = try await makeSUT(
            entitlement: makeEntitlement(plan: .pro, proStatus: nil)
        )
        await fixture.service.refresh()
        #expect(fixture.service.isPro)
    }

    @Test("false — backend free, local subscribed waits for backend verification")
    func localStoreKitCannotGrantPro() async throws {
        let fixture = try await makeSUT(
            entitlement: makeEntitlement(plan: .free),
            storeKitIsPro: true
        )
        await fixture.service.refresh()
        #expect(!fixture.service.isPro)
        #expect(fixture.service.isAwaitingBackendVerification)
    }

    @Test("true — both backend and StoreKit confirm Pro")
    func isProBothSources() async throws {
        let fixture = try await makeSUT(
            entitlement: makeEntitlement(plan: .pro, proStatus: "active"),
            storeKitIsPro: true
        )
        await fixture.service.refresh()
        #expect(fixture.service.isPro)
        #expect(!fixture.service.isAwaitingBackendVerification)
    }

    @Test("false — backend unavailable, local subscribed remains fail closed")
    func backendUnavailableStoreKitSubscribed() async throws {
        let fixture = try await makeSUT(
            storeKitIsPro: true,
            networkShouldFail: true
        )
        await fixture.service.refresh()
        #expect(!fixture.service.isPro)
        // Re-expressed from the deleted free-start gate (CL-121): with no backend
        // answer the plan is unconfirmed, which grants nothing and is not Free.
        #expect(fixture.service.planAuthority == .unknown)
        #expect(fixture.service.isAwaitingBackendVerification)
    }

    @Test("false — unknown plan treated as free")
    func isProUnknownPlan() async throws {
        let fixture = try await makeSUT(
            entitlement: makeEntitlement(plan: .unknown("future_tier"))
        )
        await fixture.service.refresh()
        #expect(!fixture.service.isPro)
    }
}

// MARK: - Offline cache tests

@Suite("EntitlementService — offline cache")
@MainActor
struct EntitlementServiceCacheTests {

    @Test("init reads from cache — returns Pro state without a network call")
    func initReadsProcache() async throws {
        let store = freshStore()

        // First service populates the cache with a Pro entitlement.
        let fixture1 = try await makeSUT(
            entitlement: makeEntitlement(plan: .pro, proStatus: "active"),
            store: store
        )
        await fixture1.service.refresh()
        #expect(fixture1.service.isPro)

        // Second service uses the same store — network is offline.
        let fixture2 = try await makeSUT(
            networkShouldFail: true,
            store: store
        )
        // No refresh called — reads from cache in init.
        #expect(fixture2.service.isPro)
    }

    @Test("cache updates after a successful refresh")
    func cacheUpdatesOnSuccess() async throws {
        let store = freshStore()

        let mockClient = MockAPIClient()
        try await mockClient.setStub(
            EntitlementResponse(
                entitlement: makeEntitlement(plan: .free),
                paywall: nil
            ),
            for: "/book/me/entitlements"
        )
        let service = EntitlementService(
            storeKitService: StubSKService(),
            apiClient: mockClient,
            store: store
        )
        await service.refresh()
        #expect(!service.isPro)

        // Switch stub to Pro.
        try await mockClient.setStub(
            EntitlementResponse(
                entitlement: makeEntitlement(plan: .pro, proStatus: "active"),
                paywall: nil
            ),
            for: "/book/me/entitlements"
        )
        await service.refresh()
        #expect(service.isPro)

        // A fresh service from the same store reads the updated cache.
        let offlineClient = MockAPIClient()
        await offlineClient.setDefault(.failure(.offline))
        let service2 = EntitlementService(
            storeKitService: StubSKService(),
            apiClient: offlineClient,
            store: store
        )
        #expect(service2.isPro)
    }

    @Test("refresh failure does not reset cached Pro state")
    func refreshFailureKeepsState() async throws {
        let store = freshStore()

        let mockClient = MockAPIClient()
        try await mockClient.setStub(
            EntitlementResponse(
                entitlement: makeEntitlement(plan: .pro, proStatus: "active"),
                paywall: nil
            ),
            for: "/book/me/entitlements"
        )
        let service = EntitlementService(
            storeKitService: StubSKService(),
            apiClient: mockClient,
            store: store
        )
        await service.refresh()
        #expect(service.isPro)

        // Network dies.
        await mockClient.setDefault(.failure(.offline))
        await service.refresh()

        // Still Pro — cached state is preserved.
        #expect(service.isPro)
    }

    @Test("StoreKit failure does not reset entitlement")
    func storeKitFailureKeepsState() async throws {
        let fixture = try await makeSUT(
            entitlement: makeEntitlement(plan: .pro, proStatus: "active"),
            storeKitShouldThrow: true
        )
        await fixture.service.refresh()
        // Backend Pro survives StoreKit failure.
        #expect(fixture.service.isPro)
    }
}

// MARK: - Initial state from cache

@Suite("EntitlementService — initial state")
@MainActor
struct EntitlementServiceInitTests {

    @Test("isPro false before any refresh and cache empty")
    func initialStateFalse() throws {
        let service = EntitlementService(
            storeKitService: StubSKService(),
            apiClient: MockAPIClient(),
            store: freshStore()
        )
        #expect(!service.isPro)
        // Re-expressed from the deleted free-start gate (CL-121).
        #expect(service.planAuthority == .unknown)
    }

    @Test("isPro true from cache on init — no network needed")
    func initialStateFromProCache() throws {
        let store = freshStore()
        try store.set(
            makeEntitlement(plan: .pro, proStatus: "active"),
            forKey: "com.chapterflow.entitlement.v1"
        )
        // CF2-019: warming a cached Pro offline now requires a fresh lease proving
        // recent server-verified authority.
        let verifiedNow = Date()
        EntitlementLeaseStore(store: store).save(
            EntitlementLeaseRecord(lastVerifiedAt: verifiedNow, highWaterMark: verifiedNow)
        )
        let service = EntitlementService(
            storeKitService: StubSKService(),
            apiClient: MockAPIClient(),
            store: store
        )
        #expect(service.isPro)
    }
}
