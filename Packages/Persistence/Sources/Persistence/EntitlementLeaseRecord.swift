import Foundation

/// The account-scoped persisted lease state for cached entitlement authority
/// (CF2-019, `D2-ENTITLEMENT-LEASE`).
///
/// Stored alongside the cached entitlement, keyed through an account-scoped
/// ``KeyValueStore`` (the `keyPrefix` supplied by the session composition root),
/// so account A's lease is never visible to account B. This record is a **sidecar**
/// to the entitlement cache: it carries the freshness metadata without changing the
/// legacy entitlement cache shape, and degrading a lease NEVER deletes it — the
/// authority revalidates on the next server contact.
public struct EntitlementLeaseRecord: Codable, Sendable, Equatable {

    /// When the server last confirmed entitlement authority (server-authority
    /// timestamp). `nil` means no authority has been established; the lease policy
    /// treats that as fail-closed.
    public var lastVerifiedAt: Date?

    /// The greatest wall-clock instant ever observed while evaluating this lease.
    /// Persisted so a later backward clock jump cannot make a stale verification
    /// look recent.
    public var highWaterMark: Date?

    public init(lastVerifiedAt: Date? = nil, highWaterMark: Date? = nil) {
        self.lastVerifiedAt = lastVerifiedAt
        self.highWaterMark = highWaterMark
    }
}

/// A thin, account-scoped persistence seam for ``EntitlementLeaseRecord``.
///
/// Backed by a ``KeyValueStore`` whose `keyPrefix` provides account isolation.
/// A corrupt or undecodable record reads back as `nil`, which the lease policy
/// treats as fail-closed unentitled.
public struct EntitlementLeaseStore {

    /// The storage key for the lease sidecar record. Account scoping is applied by
    /// the underlying store's `keyPrefix`, not by this key.
    public static let storageKey = "com.chapterflow.entitlement.lease.v1"

    private let store: KeyValueStore

    public init(store: KeyValueStore) {
        self.store = store
    }

    /// Returns the persisted record, or `nil` when absent or corrupt.
    public func load() -> EntitlementLeaseRecord? {
        store.value(EntitlementLeaseRecord.self, forKey: Self.storageKey)
    }

    /// Persists `record`. Failures are swallowed: a best-effort lease write must
    /// never surface as a user-facing error, and a missing write simply fails
    /// closed on the next read.
    public func save(_ record: EntitlementLeaseRecord) {
        try? store.set(record, forKey: Self.storageKey)
    }
}
