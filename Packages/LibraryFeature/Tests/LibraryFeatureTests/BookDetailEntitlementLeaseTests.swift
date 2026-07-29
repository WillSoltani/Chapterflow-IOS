import CoreKit
import Foundation
import Models
import Persistence
import Testing
@testable import LibraryFeature

/// Entitlement gating on Book Detail: a gated book routes to the paywall through
/// a live route, an entitled user (including inside the ENT-02 offline lease
/// window) reaches the reader, and a lapsed lease degrades to unentitled without
/// ever dead-ending or inventing access (WP-LIB-DETAIL-01, ENT-02 / CF2-019).
@MainActor
@Suite("Book Detail — entitlement gating and the ENT-02 lease (WP-LIB-DETAIL-01)")
struct BookDetailEntitlementLeaseTests {

    // MARK: - Fixtures

    /// A fixed instant to verify entitlement authority at.
    static let verifiedAt = Date(timeIntervalSince1970: 1_800_000_000)

    /// A lease over the injected clock and, optionally, the account-scoped
    /// authority the app's entitlement service persists (the sidecar record plus
    /// the entitlement it last had confirmed).
    static func lease(
        clock: MutableClock,
        record: EntitlementLeaseRecord? = nil,
        authority: VerifiedEntitlementAuthority? = nil
    ) -> BookDetailEntitlementLease {
        BookDetailEntitlementLease(
            policy: EntitlementLeasePolicy(),
            loadRecord: { record },
            loadVerifiedAuthority: { authority },
            now: { clock.now }
        )
    }

    /// The persisted authority an already-entitled account carries into a cold
    /// screen: verified at `verifiedAt`, exactly as `EntitlementService` writes it.
    static func persistedAuthority(
        _ response: EntitlementResponse,
        verifiedAt: Date = BookDetailEntitlementLeaseTests.verifiedAt
    ) -> VerifiedEntitlementAuthority {
        VerifiedEntitlementAuthority(entitlement: response.entitlement, verifiedAt: verifiedAt)
    }

    // MARK: - Lease behaviour

    @Test("an entitlement that was never verified fails closed to the paywall, not a dead end")
    func neverVerifiedEntitlementFailsClosedToThePaywall() async {
        // No authority was ever established on this screen, so the ENT-02 lease
        // has nothing to honor. Access is never granted locally — but the screen
        // must still offer a live route instead of an "Access Unavailable" wall.
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement(),
            entitlementError: .offline
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)
        var paywallShown = 0
        var readerOpened = 0
        model.onShowPaywall = { paywallShown += 1 }
        model.onOpenReader = { _, _, _ in readerOpened += 1 }

        await model.fetch()

        #expect(model.primaryAction == .showPaywall)
        #expect(!model.isEntitlementLeased, "nothing was ever verified, so nothing can be leased")
        #expect(model.manifest != nil, "the gated state must not blank the public metadata")
        if case .unavailable = model.entitlementState { } else {
            Issue.record("expected an explicitly unavailable entitlement lane")
        }

        await model.performPrimaryAction()
        #expect(paywallShown == 1, "an unverifiable entitlement must not dead-end the screen")
        #expect(readerOpened == 0, "access is never granted locally")
    }

    @Test("an entitlement verified moments ago stays usable when the live check fails")
    func honoredLeaseKeepsVerifiedEntitlementUsable() async {
        // ENT-02: previously-granted access is honored while the last
        // server-verified authority is recent. Here it was verified seconds ago.
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        await repo.failEntitlement(with: .offline)
        await model.fetch()

        #expect(
            model.primaryAction == .startReading,
            "an entitled user inside the offline lease window must not be dead-ended"
        )
    }

    /// Here only the entitlement endpoint is failing (a flaky entitlement service,
    /// not a fully offline device), so `startBook` still lands. The fully-offline
    /// case is covered by ``leasedStartFailureIsTruthful``.
    @Test("an entitled user inside the ENT-02 offline lease window opens the reader")
    func honoredLeaseWindowOpensTheReader() async {
        let clock = MutableClock(Self.verifiedAt)
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(clock: clock)
        )
        var opened: OpenedReader?
        model.onOpenReader = { OpenedReader.capture(&opened, $0, $1, $2) }

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        // Six days later, offline: still inside the seven-day lease.
        await repo.failEntitlement(with: .offline)
        clock.now = Self.verifiedAt.addingTimeInterval(6 * 24 * 60 * 60)
        await model.fetch()

        #expect(model.isEntitlementLeased, "the lease must honor the last verified authority")
        #expect(model.primaryAction == .startReading)

        await model.performPrimaryAction()
        #expect(opened != nil, "an entitled user inside the lease reaches the reader")
        #expect(model.startError == nil)
    }

    @Test("a leased user whose start call fails is told, not shown a phantom start")
    func leasedStartFailureIsTruthful() async {
        // Fully offline: the lease keeps the control live and correctly labelled,
        // but the server never confirmed a start, so nothing may pretend it did.
        let clock = MutableClock(Self.verifiedAt)
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(
                clock: clock,
                record: EntitlementLeaseRecord(lastVerifiedAt: Self.verifiedAt),
                authority: Self.persistedAuthority(BookDetailModelTests.proEntitlement())
            )
        )
        var opened: OpenedReader?
        model.onOpenReader = { OpenedReader.capture(&opened, $0, $1, $2) }

        await repo.failEntitlement(with: .offline)
        await repo.failStart(with: .offline)
        await model.fetch()
        #expect(model.primaryAction == .startReading)

        await model.performPrimaryAction()

        #expect(opened == nil, "an unconfirmed start must not open the reader")
        #expect(model.startError?.category == .connection, "the failure must be surfaced")
        #expect(!model.isStarting)
        #expect(model.primaryAction == .startReading, "the control stays live for a retry")
    }

    @Test("an expired ENT-02 lease degrades to unentitled and routes to the paywall")
    func expiredLeaseDegradesToThePaywall() async {
        let clock = MutableClock(Self.verifiedAt)
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(clock: clock)
        )
        var paywallShown = 0
        var readerOpened = 0
        model.onShowPaywall = { paywallShown += 1 }
        model.onOpenReader = { _, _, _ in readerOpened += 1 }

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        // Eight days later, still offline: the lease has lapsed.
        await repo.failEntitlement(with: .offline)
        clock.now = Self.verifiedAt.addingTimeInterval(8 * 24 * 60 * 60)
        await model.fetch()

        #expect(!model.isEntitlementLeased, "a lapsed lease must not keep granting access")
        #expect(model.primaryAction == .showPaywall)

        await model.performPrimaryAction()
        #expect(paywallShown == 1, "a lapsed lease routes to the paywall, never a dead end")
        #expect(readerOpened == 0)
    }

    @Test("a backward clock jump cannot revive a lapsed lease")
    func clockRollbackCannotReviveTheLease() async {
        let clock = MutableClock(Self.verifiedAt)
        // The account-scoped sidecar the app's entitlement authority persists
        // already observed an instant well past the lease window.
        let record = EntitlementLeaseRecord(
            lastVerifiedAt: Self.verifiedAt,
            highWaterMark: Self.verifiedAt.addingTimeInterval(30 * 24 * 60 * 60)
        )
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(clock: clock, record: record)
        )

        await model.fetch()
        #expect(model.primaryAction == .startReading)

        // The device clock is wound back to the moment of verification.
        await repo.failEntitlement(with: .offline)
        clock.now = Self.verifiedAt.addingTimeInterval(60)
        await model.fetch()

        #expect(!model.isEntitlementLeased, "the high-water mark must survive a clock rollback")
        #expect(model.primaryAction == .showPaywall)
    }

    // MARK: - ENT-02 authority the app already holds (cold screen)

    @Test("an entitled user opening Book Detail cold and offline is not sent to the paywall")
    func persistedAuthorityHonorsTheLeaseOnAColdScreen() async {
        // Cold launch offline: the entitlement endpoint is unreachable and this
        // model has never verified anything itself. The app's own authority says
        // the account is Pro and was verified three days ago, well inside the
        // seven-day ENT-02 window — so the gate the server never asserted must
        // not appear here either.
        let clock = MutableClock(Self.verifiedAt.addingTimeInterval(3 * 24 * 60 * 60))
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        await repo.failEntitlement(with: .offline)
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(
                clock: clock,
                record: EntitlementLeaseRecord(lastVerifiedAt: Self.verifiedAt),
                authority: Self.persistedAuthority(BookDetailModelTests.proEntitlement())
            )
        )

        // The FIRST fetch on this model — no prior success to lean on.
        await model.fetch()

        #expect(
            model.isEntitlementLeased,
            "the persisted authority must be honored on a cold screen, not ignored"
        )
        #expect(
            model.primaryAction == .startReading,
            "an entitled account must not be shown Unlock Book on its first offline open"
        )
        #expect(model.entitlement?.plan == .pro)
    }

    @Test("a free user with a start left keeps Start Reading on a cold offline open")
    func persistedAuthorityKeepsFreeStartsOnAColdScreen() async {
        let clock = MutableClock(Self.verifiedAt.addingTimeInterval(60))
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeWithSlotEntitlement()
        )
        await repo.failEntitlement(with: .offline)
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(
                clock: clock,
                record: EntitlementLeaseRecord(lastVerifiedAt: Self.verifiedAt),
                authority: Self.persistedAuthority(BookDetailModelTests.freeWithSlotEntitlement())
            )
        )

        await model.fetch()

        #expect(
            model.primaryAction == .startReading,
            "a remaining free start must not be relabelled Unlock Book by an outage"
        )
    }

    @Test("a lapsed persisted authority still fails closed to the paywall")
    func lapsedPersistedAuthorityFailsClosed() async {
        let clock = MutableClock(Self.verifiedAt.addingTimeInterval(8 * 24 * 60 * 60))
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        await repo.failEntitlement(with: .offline)
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(
                clock: clock,
                record: EntitlementLeaseRecord(lastVerifiedAt: Self.verifiedAt),
                authority: Self.persistedAuthority(BookDetailModelTests.proEntitlement())
            )
        )
        var paywallShown = 0
        model.onShowPaywall = { paywallShown += 1 }

        await model.fetch()

        #expect(!model.isEntitlementLeased, "an eight-day-old authority is outside the lease")
        #expect(model.primaryAction == .showPaywall)

        await model.performPrimaryAction()
        #expect(paywallShown == 1, "a lapsed authority routes to the paywall, never a dead end")
    }

    @Test("the account-scoped lease reads exactly what the app's authority persisted")
    func accountScopedLeaseReadsPersistedAuthority() throws {
        let suite = "book-detail-lease-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let accountA = KeyValueStore(defaults: defaults, keyPrefix: "account.a.")
        let leaseA = BookDetailEntitlementLease.accountScoped(store: accountA)
        #expect(
            leaseA.loadVerifiedAuthority() == nil,
            "an account with nothing persisted must fail closed, not invent authority"
        )

        // Half the authority is not authority: a verification instant with no
        // cached entitlement grants nothing.
        EntitlementLeaseStore(store: accountA)
            .save(EntitlementLeaseRecord(lastVerifiedAt: Self.verifiedAt))
        #expect(leaseA.loadVerifiedAuthority() == nil)

        try accountA.set(
            BookDetailModelTests.proEntitlement().entitlement,
            forKey: BookDetailEntitlementLease.entitlementCacheKey
        )
        #expect(leaseA.loadVerifiedAuthority()?.verifiedAt == Self.verifiedAt)
        #expect(leaseA.loadVerifiedAuthority()?.entitlement.plan == .pro)

        let accountB = KeyValueStore(defaults: defaults, keyPrefix: "account.b.")
        #expect(
            BookDetailEntitlementLease.accountScoped(store: accountB).loadVerifiedAuthority() == nil,
            "account A's entitlement must never be visible to account B"
        )
    }
}
