#if DEBUG
import Foundation

// swiftlint:disable line_length
/// Deployed-shape bodies for the hermetic `/book/me/billing/apple/verify` route (CL-004).
///
/// Provenance: the deployed backend `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/_lib/apple-verify-service-core.ts`:
///
/// - `:68-77` types the reply:
///   `{ transactionState: "active" | "expired" | "revoked"; entitlement: { plan: string;
///   proStatus: string; proSource?: string; currentPeriodEnd?: string; cancelAtPeriodEnd: boolean } }`
/// - `:384-395` builds it:
///   `return { transactionState, entitlement: { plan: entitlement?.plan ?? fallbackPlan,
///   proStatus: entitlement?.proStatus ?? fallbackStatus, proSource: entitlement?.proSource ??
///   (transactionState === "active" ? "apple" : undefined), currentPeriodEnd:
///   entitlement?.currentPeriodEnd, cancelAtPeriodEnd: entitlement?.cancelAtPeriodEnd ?? false } };`
///   (`proSource` and `currentPeriodEnd` are omitted from the JSON when undefined).
///
/// The reply never carries `freeBookSlots`, `unlockedBookIds`, `unlockedBooksCount`,
/// `remainingFreeStarts`, the license fields or `paywall`. The registry/bundle
/// `apple-verify.post` `responseBody` does, but the builder never produces it, so it is
/// not used here. The full entitlement comes from `GET /book/me/entitlements` only.
///
/// Not yet routed: `CFStubRoutes.swift` (W2-SURFACES' file this wave) still answers the
/// verify row with the full entitlement. The integrator points that row at ``appleVerifyActive``
/// (W2-PAYWALL integration note). No XCUI journey reaches the route today.
nonisolated enum CFStubBillingFixtures {

    /// An active Apple transaction whose entitlement record exists (`:384-395`).
    static let appleVerifyActive = """
    {"transactionState":"active","entitlement":{"plan":"PRO","proStatus":"active","proSource":"apple","currentPeriodEnd":"2027-01-01T00:00:00.000Z","cancelAtPeriodEnd":false}}
    """

    /// An expired Apple transaction with no entitlement record: every fallback
    /// (`:377-395`), so no `proSource` and no `currentPeriodEnd`.
    static let appleVerifyExpired = """
    {"transactionState":"expired","entitlement":{"plan":"FREE","proStatus":"inactive","cancelAtPeriodEnd":false}}
    """
}
// swiftlint:enable line_length
#endif
