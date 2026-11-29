import Foundation
import Models
import CoreKit
import Networking

/// ``EntitlementRepository`` backed by the ChapterFlow REST API.
///
/// No production code calls it (CL-121 remainder): kept only as the mapped
/// `apple-verify.post` contract producer. Justification, blocker and follow-up:
/// `scripts/tests/test_ci_binary_hygiene.py`.
public actor LiveEntitlementRepository: EntitlementRepository {

    private let client: any APIClientProtocol

    public init(client: any APIClientProtocol) {
        self.client = client
    }

    public func getEntitlements() async throws -> EntitlementResponse {
        try await client.send(Endpoints.getEntitlements())
    }

    public func verifyAppleTransaction(_ jws: String) async throws -> EntitlementResponse {
        let endpoint = try Endpoint(
            method: .post,
            path: "/book/me/billing/apple/verify",
            body: AppleVerifyBody(transactionJWS: jws)
        )
        return try await client.send(endpoint)
    }
}

// MARK: - Private

private struct AppleVerifyBody: Encodable, Sendable {
    let transactionJWS: String
}
