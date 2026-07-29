import Foundation
import Models
import Persistence

// MARK: - Offline entitlement lease seam (ENT-02 / CF2-019)

/// An entitlement the server confirmed, together with when it confirmed it.
///
/// This is what the ENT-02 lease is evaluated against. It is only ever *read* by
/// Book Detail — the screen never establishes or extends authority.
public struct VerifiedEntitlementAuthority: Sendable {
    public let entitlement: Entitlement
    public let verifiedAt: Date

    public init(entitlement: Entitlement, verifiedAt: Date) {
        self.entitlement = entitlement
        self.verifiedAt = verifiedAt
    }
}

/// Read-only seam onto the app's offline entitlement authority.
///
/// Book Detail never establishes, extends, or persists entitlement authority —
/// that belongs to the app's `EntitlementService`. What this screen needs is the
/// same *question* answered at its own decision point: is the entitlement that
/// was last verified with the server still honored right now?
///
/// It answers with the same primitives that authority uses:
/// - ``EntitlementLeasePolicy`` (Models) — the single lease-duration policy;
/// - ``EntitlementLeaseRecord`` (Persistence) — the account-scoped sidecar the
///   authority persists, read here only for its monotonic high-water mark so a
///   backward clock jump cannot extend this screen's view of the lease either;
/// - an injected wall clock (NET-02 seam), evaluated live at every decision.
///
/// The lease only ever **narrows**: it can keep a *previously server-verified*
/// entitlement usable while offline, and it never grants access the server never
/// granted. When it expires, Book Detail degrades to unentitled and routes to the
/// paywall — it never dead-ends and it never invents an entitlement.
@MainActor
public struct BookDetailEntitlementLease {

    /// The lease policy. Defaults to the root-set duration shared with the app's
    /// entitlement authority.
    public let policy: EntitlementLeasePolicy

    /// Loads the account-scoped lease sidecar, or `nil` when this composition has
    /// no persisted authority (previews, guest browse, unit tests). Read-only —
    /// Book Detail never writes the record.
    public let loadRecord: () -> EntitlementLeaseRecord?

    /// Loads the entitlement the app's authority last had confirmed by the server,
    /// with the instant it was confirmed. `nil` when no authority has been
    /// established for this account, which fails closed.
    ///
    /// This is what makes the lease work on a **cold** screen: an entitled user who
    /// opens Book Detail while offline is evaluated against the authority the app
    /// already holds, instead of being shown a paywall until some later fetch on
    /// this same screen happens to succeed.
    public let loadVerifiedAuthority: () -> VerifiedEntitlementAuthority?

    /// Injected wall clock. Evaluated live, never cached across decisions.
    public let now: () -> Date

    public init(
        policy: EntitlementLeasePolicy = EntitlementLeasePolicy(),
        loadRecord: @escaping () -> EntitlementLeaseRecord? = { nil },
        loadVerifiedAuthority: @escaping () -> VerifiedEntitlementAuthority? = { nil },
        now: @escaping () -> Date = { Date() }
    ) {
        self.policy = policy
        self.loadRecord = loadRecord
        self.loadVerifiedAuthority = loadVerifiedAuthority
        self.now = now
    }

    /// The default composition: system clock, no persisted sidecar. A screen with
    /// this lease still honors an entitlement it verified itself, and still fails
    /// closed once that verification ages out.
    public static let systemClock = BookDetailEntitlementLease()

    /// The key the app's entitlement authority (`PaywallFeature`'s
    /// `EntitlementService`) caches the last server-confirmed ``Entitlement``
    /// under, in the same account-scoped store as the lease sidecar.
    ///
    /// Mirrored here because LibraryFeature must not depend on PaywallFeature.
    /// It is only ever **read**: this screen cannot create, extend or widen
    /// entitlement, and a missing or undecodable value simply fails closed.
    public static let entitlementCacheKey = "com.chapterflow.entitlement.v1"

    /// Reads the lease sidecar and the cached entitlement from the account-scoped
    /// key-value store the app's entitlement authority writes. Account isolation
    /// comes from the store's `keyPrefix`, so account A's entitlement is never
    /// visible to account B.
    public static func accountScoped(
        store: KeyValueStore,
        policy: EntitlementLeasePolicy = EntitlementLeasePolicy(),
        now: @escaping () -> Date = { Date() }
    ) -> BookDetailEntitlementLease {
        let leaseStore = EntitlementLeaseStore(store: store)
        return BookDetailEntitlementLease(
            policy: policy,
            loadRecord: { leaseStore.load() },
            loadVerifiedAuthority: {
                // Both halves are required: an entitlement with no verification
                // instant has no lease to be measured against, and a verification
                // instant with no entitlement grants nothing. Either missing means
                // no honored authority.
                guard let verifiedAt = leaseStore.load()?.lastVerifiedAt,
                      let entitlement = store.value(
                        Entitlement.self,
                        forKey: Self.entitlementCacheKey
                      )
                else { return nil }
                return VerifiedEntitlementAuthority(
                    entitlement: entitlement,
                    verifiedAt: verifiedAt
                )
            },
            now: now
        )
    }
}
