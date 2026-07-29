import Foundation
import Models
import Persistence

// MARK: - Offline entitlement lease seam (ENT-02 / CF2-019)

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

    /// Injected wall clock. Evaluated live, never cached across decisions.
    public let now: () -> Date

    public init(
        policy: EntitlementLeasePolicy = EntitlementLeasePolicy(),
        loadRecord: @escaping () -> EntitlementLeaseRecord? = { nil },
        now: @escaping () -> Date = { Date() }
    ) {
        self.policy = policy
        self.loadRecord = loadRecord
        self.now = now
    }

    /// The default composition: system clock, no persisted sidecar. A screen with
    /// this lease still honors an entitlement it verified itself, and still fails
    /// closed once that verification ages out.
    public static let systemClock = BookDetailEntitlementLease()

    /// Reads the lease sidecar from the account-scoped key-value store the app's
    /// entitlement authority writes. Account isolation comes from the store's
    /// `keyPrefix`, so account A's lease is never visible to account B.
    public static func accountScoped(
        store: KeyValueStore,
        policy: EntitlementLeasePolicy = EntitlementLeasePolicy(),
        now: @escaping () -> Date = { Date() }
    ) -> BookDetailEntitlementLease {
        let leaseStore = EntitlementLeaseStore(store: store)
        return BookDetailEntitlementLease(
            policy: policy,
            loadRecord: { leaseStore.load() },
            now: now
        )
    }
}
