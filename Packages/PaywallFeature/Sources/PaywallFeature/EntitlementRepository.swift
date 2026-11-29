import Models
import CoreKit

/// Data-access protocol for fetching entitlement state from the server.
///
/// - ``LiveEntitlementRepository`` hits the real API.
///
/// No production code calls this pair (CL-121 remainder). It is kept, not
/// deleted, only because `LiveEntitlementRepository.verifyAppleTransaction` is
/// a mapped contract producer; the blocker, the follow-up that removes it and
/// the check that it gains no caller are in `scripts/tests/test_ci_binary_hygiene.py`.
public protocol EntitlementRepository: Sendable {
    /// Fetches entitlement + paywall config.
    /// Maps to `GET /book/me/entitlements`.
    func getEntitlements() async throws -> EntitlementResponse

    /// Posts a signed Apple JWS transaction for server-side verification and PRO grant.
    /// Maps to `POST /book/me/billing/apple/verify`.
    func verifyAppleTransaction(_ jws: String) async throws -> EntitlementResponse
}
