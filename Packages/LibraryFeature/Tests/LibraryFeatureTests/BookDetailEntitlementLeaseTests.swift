import CoreKit
import Foundation
import Models
import Persistence
import Testing
@testable import LibraryFeature

/// Entitlement gating on Book Detail, in three distinct states
/// (WP-LIB-DETAIL-01, ENT-02 / CF2-019):
///
/// - **entitled** — verified, or leased inside the ENT-02 window: the reader opens.
/// - **known-unentitled** — the server (or the leased copy of its last answer)
///   says there is no access: the paywall is the truthful action.
/// - **unknown** — no authority could be established at all: access is never
///   granted, and the screen never claims the user must pay either. The action
///   fails closed to disabled with the lane's retry notice.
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

    @Test("an entitlement that was never verified disables the action instead of selling the book")
    func neverVerifiedEntitlementFailsClosedToDisabled() async {
        // No authority was ever established on this screen, so the ENT-02 lease
        // has nothing to honor. Access is never granted locally — and the screen
        // must not claim the opposite either: telling an entitled user to buy the
        // book is a lie about their account. Fail closed to a disabled action with
        // the lane's retry notice.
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

        #expect(model.primaryAction == .disabled)
        #expect(!model.isEntitlementLeased, "nothing was ever verified, so nothing can be leased")
        #expect(model.manifest != nil, "the unknown lane must not blank the public metadata")
        if case .unavailable = model.entitlementState { } else {
            Issue.record("expected an explicitly unavailable entitlement lane")
        }

        await model.performPrimaryAction()
        #expect(paywallShown == 0, "an unverifiable entitlement must never claim the user must pay")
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

    @Test("an expired ENT-02 lease stops granting access without claiming the user must pay")
    func expiredLeaseDegradesToDisabled() async {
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
        #expect(
            model.primaryAction == .disabled,
            "a lapsed lease means the entitlement is UNKNOWN, not that the user is unentitled"
        )

        await model.performPrimaryAction()
        #expect(paywallShown == 0, "an unverified account must not be told to buy the book again")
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
        #expect(model.primaryAction == .disabled)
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

    @Test("a lapsed persisted authority still fails closed, and still makes no paywall claim")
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
        #expect(model.primaryAction == .disabled)

        await model.performPrimaryAction()
        #expect(paywallShown == 0, "an unverifiable entitlement is never a paywall claim")
    }

    // MARK: - Known-unentitled (the paywall path that IS correct)

    @Test("a verified entitlement with no access is the one state that offers the paywall")
    func knownUnentitledOffersThePaywall() async {
        // The server ANSWERED: this account has no slots and no unlock for this
        // book. That is authority, so selling the book is the truthful action.
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeLockedEntitlement()
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repo)
        var paywallShown = 0
        model.onShowPaywall = { paywallShown += 1 }

        await model.fetch()
        #expect(model.primaryAction == .showPaywall)

        await model.performPrimaryAction()
        #expect(paywallShown == 1)
    }

    @Test("a LEASED entitlement with no access still offers the paywall")
    func leasedUnentitledOffersThePaywall() async {
        // The live check failed, but the last server-verified authority is inside
        // the ENT-02 window and it says this account has no access. That verdict
        // came from the server, so the paywall is still the truthful action —
        // only an entitlement that could never be established disables it.
        let clock = MutableClock(Self.verifiedAt.addingTimeInterval(60))
        let repo = ProgrammableDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.freeLockedEntitlement()
        )
        await repo.failEntitlement(with: .offline)
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: repo,
            entitlementLease: Self.lease(
                clock: clock,
                record: EntitlementLeaseRecord(lastVerifiedAt: Self.verifiedAt),
                authority: Self.persistedAuthority(BookDetailModelTests.freeLockedEntitlement())
            )
        )

        await model.fetch()

        #expect(model.isEntitlementLeased)
        #expect(model.primaryAction == .showPaywall)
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
