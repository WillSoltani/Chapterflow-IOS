import Foundation

/// The result of evaluating whether previously-granted entitlement access is
/// still honored while offline.
public enum EntitlementLeaseVerdict: Sendable, Equatable {
    /// The last server-verified authority is recent enough that previously
    /// granted access is honored offline.
    case honored
    /// The lease has lapsed (or was never established). The presentation must
    /// degrade to unentitled without destroying the cached record; it revalidates
    /// on the next server contact.
    case expired
}

/// The output of an ``EntitlementLeasePolicy`` evaluation.
public struct EntitlementLeaseEvaluation: Sendable, Equatable {
    public let verdict: EntitlementLeaseVerdict

    /// The monotonic high-water mark the caller should persist. It is the greatest
    /// wall-clock instant ever observed, so a later backward clock jump cannot
    /// reduce the computed lease age.
    public let highWaterMark: Date

    public init(verdict: EntitlementLeaseVerdict, highWaterMark: Date) {
        self.verdict = verdict
        self.highWaterMark = highWaterMark
    }
}

/// Fail-closed freshness lease over cached entitlement authority (CF2-019).
///
/// Decision `D2-ENTITLEMENT-LEASE` = `NO_OFFLINE_NEW_ACCESS_WITHOUT_FRESH_AUTHORITY`:
/// a previously-granted Pro entitlement is honored offline only while the last
/// server-verified authority is recent. This policy only ever **narrows** what the
/// cache would grant — it never grants beyond the last server-verified state, and it
/// never grants NEW access offline (the cache can only contain previously granted
/// state). StoreKit local state alone never grants (see AGENTS.md §15).
///
/// The lease boundary is **half-open**: access is honored on `[0, leaseDuration)`
/// and is `expired` at or after exactly `leaseDuration` since `lastVerifiedAt`.
///
/// **Clock-rollback guard:** age is measured against `max(now, highWaterMark)`,
/// where `highWaterMark` is the greatest instant ever observed (seeded from
/// `lastVerifiedAt`). Moving the device clock backwards therefore cannot extend the
/// lease — the age never shrinks below what an earlier, later-in-time evaluation saw.
public struct EntitlementLeasePolicy: Sendable, Equatable {

    /// Root-set default lease duration: previously-granted Pro is honored offline
    /// for up to seven days since the last server-verified authority. Owner-tunable;
    /// this is the single named constant for the policy.
    public static let defaultLeaseDuration: TimeInterval = 7 * 24 * 60 * 60

    /// How long a server-verified authority is honored offline.
    public let leaseDuration: TimeInterval

    public init(leaseDuration: TimeInterval = EntitlementLeasePolicy.defaultLeaseDuration) {
        self.leaseDuration = leaseDuration
    }

    /// Evaluates the lease.
    ///
    /// - Parameters:
    ///   - lastVerifiedAt: When the server last confirmed authority. `nil` (missing
    ///     or corrupt) fails closed to `.expired`.
    ///   - highWaterMark: The greatest wall-clock instant previously observed, if any.
    ///   - now: The current wall-clock instant from the injected now-provider.
    /// - Returns: The verdict plus the advanced high-water mark to persist.
    public func evaluate(
        lastVerifiedAt: Date?,
        highWaterMark: Date?,
        now: Date
    ) -> EntitlementLeaseEvaluation {
        // The instant to compare against never drops below the highest previously
        // trusted instant, so a backward clock jump cannot make an old verification
        // look recent.
        let floor = highWaterMark ?? lastVerifiedAt ?? now
        let effectiveNow = max(now, floor)
        let advancedHighWaterMark = max(floor, now)

        guard let lastVerifiedAt else {
            // Missing/corrupt authority timestamp — fail closed.
            return EntitlementLeaseEvaluation(verdict: .expired, highWaterMark: advancedHighWaterMark)
        }

        let age = effectiveNow.timeIntervalSince(lastVerifiedAt)
        let verdict: EntitlementLeaseVerdict = age < leaseDuration ? .honored : .expired
        return EntitlementLeaseEvaluation(verdict: verdict, highWaterMark: advancedHighWaterMark)
    }
}
