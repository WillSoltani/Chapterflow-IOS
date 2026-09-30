import Foundation
import CoreKit

// MARK: - Cache-bypassing send (a user's explicit refresh)

// Why this exists: the public catalog is served `Cache-Control: public,
// max-age=3600` (`book/books/route.ts:16-23`) and the app talks through
// `URLSession.shared`, whose `URLCache` answers a repeat GET inside that hour
// without reaching the network (measured; `APIClientCacheBypassTests`). A
// pull-to-refresh that goes through ``APIClient/send(_:)`` would therefore get
// the same stale bytes back and call them fresh.

public extension APIClientProtocol {
    /// A conformer with no HTTP cache of its own (a mock, a preview client) has
    /// nothing to bypass. A **forwarding wrapper is not such a conformer**: it
    /// must forward this to its base, as `SessionScopedAPIClient` does, or the
    /// signed-in client quietly turns every refresh back into a cached read.
    func sendBypassingCache<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try await send(endpoint)
    }
}

extension APIClient {
    /// ``send(_:)`` with `reloadIgnoringLocalCacheData`: the request always
    /// reaches the transport. The fresh response is still stored, so later
    /// cache-first reads see it.
    public func sendBypassingCache<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let successfulAttempt = try await performRequest(
            endpoint,
            terminalTransportFailurePolicy: .mapToOffline,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        let (result, _): (T, HTTPURLResponse) = try decodeSuccessfulResponse(
            successfulAttempt,
            policy: endpoint.reliabilityPolicy
        )
        return result
    }
}
