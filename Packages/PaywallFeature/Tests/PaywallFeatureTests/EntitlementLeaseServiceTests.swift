import Testing
import Foundation
import CoreKit
import Models
import Networking
import Persistence
@testable import PaywallFeature

// Offline entitlement lease integration (CF2-019, D2-ENTITLEMENT-LEASE).
//
// These tests exercise `EntitlementService`'s cache-warm path with an injected
// fixed clock — no network, no sleeps. The red-proof cases assert the leased
// behavior that does NOT hold before the gating change: a cached Pro must expire.

@MainActor
@Suite("EntitlementService — offline lease")
struct EntitlementLeaseServiceTests {

    private let day: TimeInterval = 24 * 60 * 60

    // Mirrors the private `EntitlementService.cacheKey`. Kept in sync deliberately;
    // the sidecar lease key is public via `EntitlementLeaseStore.storageKey`.
    private let entitlementCacheKey = "com.chapterflow.entitlement.v1"

    private func freshStore() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
    }

    private func proEntitlement(
        unlockedBookIds: [String] = [],
        remainingFreeStarts: Int = 0
    ) -> Entitlement {
        Entitlement(
            plan: .pro,
            proStatus: "active",
            proSource: "apple",
            freeBookSlots: 0,
            unlockedBookIds: unlockedBookIds,
            unlockedBooksCount: unlockedBookIds.count,
            remainingFreeStarts: remainingFreeStarts,
            currentPeriodEnd: nil,
            cancelAtPeriodEnd: nil,
            licenseKey: nil,
            licenseExpiresAt: nil
        )
    }

    private func freeEntitlement(unlockedBookIds: [String]) -> Entitlement {
        Entitlement(
            plan: .free,
            proStatus: nil,
            proSource: nil,
            freeBookSlots: 0,
            unlockedBookIds: unlockedBookIds,
            unlockedBooksCount: unlockedBookIds.count,
            remainingFreeStarts: 0,
            currentPeriodEnd: nil,
            cancelAtPeriodEnd: nil,
            licenseKey: nil,
            licenseExpiresAt: nil
        )
    }

    /// Seeds the cache with an entitlement and an optional lease record.
    private func seed(
        _ store: KeyValueStore,
        entitlement: Entitlement,
        lease: EntitlementLeaseRecord?
    ) throws {
        try store.set(entitlement, forKey: entitlementCacheKey)
        if let lease {
            EntitlementLeaseStore(store: store).save(lease)
        }
    }

    private func makeService(store: KeyValueStore, now: Date) -> EntitlementService {
        EntitlementService(
            storeKitService: StubStoreKitService(),
            apiClient: MockAPIClient(),
            store: store,
            now: { now }
        )
    }

    // MARK: - Red proof

    @Test("red proof — a cached Pro older than the lease degrades to unentitled")
    func expiredLeaseDegradesCachedPro() throws {
        let store = freshStore()
        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        try seed(
            store,
            entitlement: proEntitlement(),
            lease: EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified)
        )
        // 8 days after the last server-verified authority: lease expired.
        let service = makeService(store: store, now: verified.addingTimeInterval(8 * day))

        #expect(service.isPro == false)
        // Re-expressed through the plan authority (the free-start gate is deleted,
        // CL-121): an expired or missing lease is unconfirmed, never Free.
        #expect(service.planAuthority == .unknown)
    }

    @Test("honored lease — a cached Pro within the lease is still Pro offline")
    func honoredLeaseKeepsCachedPro() throws {
        let store = freshStore()
        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        try seed(
            store,
            entitlement: proEntitlement(),
            lease: EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified)
        )
        // 3 days later: still within the 7-day lease.
        let service = makeService(store: store, now: verified.addingTimeInterval(3 * day))

        #expect(service.isPro == true)
    }

    @Test("missing lease record fails closed even with a cached Pro")
    func missingLeaseFailsClosed() throws {
        let store = freshStore()
        // Cached Pro present, but NO lease sidecar (e.g. pre-lease upgrade).
        try seed(store, entitlement: proEntitlement(), lease: nil)
        let service = makeService(store: store, now: Date(timeIntervalSince1970: 1_700_000_000))

        #expect(service.isPro == false)
        // Re-expressed through the plan authority (the free-start gate is deleted,
        // CL-121): an expired or missing lease is unconfirmed, never Free.
        #expect(service.planAuthority == .unknown)
    }

    @Test("clock rollback cannot revive an expired lease")
    func clockRollbackCannotRevive() throws {
        let store = freshStore()
        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        // High-water mark already at 8 days (a prior in-time evaluation saw it).
        try seed(
            store,
            entitlement: proEntitlement(),
            lease: EntitlementLeaseRecord(
                lastVerifiedAt: verified,
                highWaterMark: verified.addingTimeInterval(8 * day)
            )
        )
        // Attacker rolls the device clock back to 1 day after verification.
        let service = makeService(store: store, now: verified.addingTimeInterval(1 * day))

        #expect(service.isPro == false)
    }

    @Test("NEW access is never granted offline once the lease expires")
    func newAccessNeverGrantedOffline() throws {
        let store = freshStore()
        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        // A free-plan account with a single server-unlocked book id.
        try seed(
            store,
            entitlement: freeEntitlement(unlockedBookIds: ["book-x"]),
            lease: EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified)
        )
        let service = makeService(store: store, now: verified.addingTimeInterval(8 * day))

        // Re-expressed through the plan authority (the per-book gate is deleted,
        // CL-121): past the lease nothing cached is honored, not even as Free.
        #expect(service.planAuthority == .unknown)
        #expect(service.isPro == false)
    }

    @Test("unlocked book stays accessible within the lease")
    func unlockedBookHonoredWithinLease() throws {
        let store = freshStore()
        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        try seed(
            store,
            entitlement: freeEntitlement(unlockedBookIds: ["book-x"]),
            lease: EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified)
        )
        let service = makeService(store: store, now: verified.addingTimeInterval(2 * day))

        // Re-expressed through the plan authority (the per-book gate is deleted,
        // CL-121): within the lease the cached server answer is still honored.
        #expect(service.planAuthority == .free(remainingFreeStarts: 0))
    }

    // MARK: - Account isolation

    @Test("account A lease never leaks into account B")
    func accountIsolation() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString) ?? .standard
        let verified = Date(timeIntervalSince1970: 1_700_000_000)

        // Account A: a cached, freshly verified Pro.
        let storeA = KeyValueStore(defaults: defaults, keyPrefix: "account.AAA.")
        try seed(
            storeA,
            entitlement: proEntitlement(),
            lease: EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified)
        )
        let serviceA = makeService(store: storeA, now: verified.addingTimeInterval(1 * day))
        #expect(serviceA.isPro == true)

        // Account B: same defaults, different prefix, no cache/lease at all.
        let storeB = KeyValueStore(defaults: defaults, keyPrefix: "account.BBB.")
        let serviceB = makeService(store: storeB, now: verified.addingTimeInterval(1 * day))
        #expect(serviceB.isPro == false)
        // Re-expressed through the plan authority (CL-121): B has no answer of its own.
        #expect(serviceB.planAuthority == .unknown)
    }

    // MARK: - Revalidation on reconnect

    @Test("revalidation on reconnect restores an expired-offline Pro")
    func revalidationRestoresPro() async throws {
        let store = freshStore()
        let verified = Date(timeIntervalSince1970: 1_700_000_000)
        try seed(
            store,
            entitlement: proEntitlement(),
            lease: EntitlementLeaseRecord(lastVerifiedAt: verified, highWaterMark: verified)
        )
        // 10 days later: offline presentation is degraded.
        let reconnectAt = verified.addingTimeInterval(10 * day)
        let api = MockAPIClient()
        try await api.setStub(
            EntitlementResponse(entitlement: proEntitlement(), paywall: nil),
            for: "/book/me/entitlements"
        )
        let service = EntitlementService(
            storeKitService: StubStoreKitService(),
            apiClient: api,
            store: store,
            now: { reconnectAt }
        )
        #expect(service.isPro == false)

        // Reconnect: the server confirms Pro, stamping fresh authority.
        await service.refresh()
        #expect(service.isPro == true)

        // The lease sidecar now reflects the fresh verification instant.
        let lease = EntitlementLeaseStore(store: store).load()
        #expect(lease?.lastVerifiedAt == reconnectAt)
    }
}
