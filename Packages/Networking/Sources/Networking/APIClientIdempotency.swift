import CoreKit
import Foundation

// MARK: - Idempotent durable writes (WP-IDEMPOTENCY-01)

/// HTTP header carrying a request's stable client mutation identity, so the
/// backend can deduplicate retried durable writes.
let idempotencyHeaderName = "Idempotency-Key"

public extension APIClientProtocol {
    /// Sends `endpoint` stamped with a stable client mutation identity,
    /// transmitted as the `Idempotency-Key` header.
    ///
    /// `idempotencyKey` is minted once at journal enqueue, persisted with the
    /// outbox entry, and reused verbatim on every retry, so the backend can
    /// replay a single stored outcome instead of double-applying. Passing
    /// `nil`/empty leaves the request unchanged; a backend that ignores the
    /// header behaves exactly as today, so this is safe to ship before any
    /// server-side dedupe is deployed.
    func send<T: Decodable & Sendable>(
        _ endpoint: Endpoint,
        idempotencyKey: String?
    ) async throws -> T {
        var stamped = endpoint
        stamped.idempotencyKey = (idempotencyKey?.isEmpty ?? true) ? nil : idempotencyKey
        return try await send(stamped)
    }
}
