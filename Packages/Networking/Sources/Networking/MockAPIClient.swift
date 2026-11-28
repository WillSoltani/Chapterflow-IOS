import Foundation
import CoreKit

#if DEBUG
/// An in-memory ``APIClientProtocol`` for previews and unit tests, so feature
/// packages can be exercised without a live network.
///
/// Configure it by stubbing responses per path (or a single default), then
/// inspect ``recordedEndpoints`` to assert on what a feature requested.
public actor MockAPIClient: APIClientProtocol {
    /// A stubbed outcome for a request.
    public enum Stub: Sendable {
        /// A success body (raw JSON object) to decode into the requested type.
        case success(Data)
        /// A typed failure to throw.
        case failure(AppError)
    }

    private var routes: [String: Stub] = [:]
    private var fallback: Stub?

    /// Every endpoint the mock has been asked to send, in order.
    public private(set) var recordedEndpoints: [Endpoint] = []

    /// The paths sent through ``sendBypassingCache(_:)``, in order. They are in
    /// ``recordedEndpoints`` too; this says which of them had to reach the origin.
    public private(set) var cacheBypassingPaths: [String] = []

    #if DEBUG
    // The stream stub is a test double: Release keeps the protocol default
    // (``EventStreamFailure/unsupported``) and grows no test-double surface.
    /// The paths sent through ``streamEvents(_:)``, in order (also in ``recordedEndpoints``).
    public private(set) var streamedPaths: [String] = []

    private struct StreamStub {
        let events: [ServerSentEvent]
        let failure: AppError?
    }

    private var streamRoutes: [String: StreamStub] = [:]
    #endif

    public init() {}

    /// Stubs a raw JSON body for requests to `path`.
    public func setStub(_ stub: Stub, for path: String) {
        routes[path] = stub
    }

    /// Stubs an `Encodable` value (encoded with ``JSONCoding/encoder``) as the
    /// success body for `path`.
    public func setStub<Value: Encodable>(_ value: Value, for path: String) throws {
        routes[path] = .success(try JSONCoding.encoder.encode(value))
    }

    /// Sets the outcome used when no per-path stub matches.
    public func setDefault(_ stub: Stub) {
        fallback = stub
    }

    public func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        recordedEndpoints.append(endpoint)
        guard let stub = routes[endpoint.path] ?? fallback else {
            throw AppError.notFound
        }
        switch stub {
        case .success(let data):
            do {
                return try JSONCoding.decoder.decode(T.self, from: data)
            } catch {
                throw AppError.decoding(error)
            }
        case .failure(let error):
            throw error
        }
    }

    public func sendBypassingCache<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        cacheBypassingPaths.append(endpoint.path)
        return try await send(endpoint)
    }

    #if DEBUG
    /// Stubs ``streamEvents(_:)`` for `path`: the events in order, then the
    /// stream finishes, or fails with `failure` when one is given (an SSE body
    /// that stopped, a 429 before any event).
    public func setStreamStub(_ events: [ServerSentEvent], failure: AppError? = nil, for path: String) {
        streamRoutes[path] = StreamStub(events: events, failure: failure)
    }

    /// Records the endpoint, then replays the path's stream stub. An unstubbed
    /// path fails with `.notFound`, as ``send(_:)`` does.
    public nonisolated func streamEvents(_ endpoint: Endpoint) -> AsyncThrowingStream<ServerSentEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                guard let stub = await self.recordStream(endpoint) else {
                    continuation.finish(throwing: AppError.notFound)
                    return
                }
                for event in stub.events {
                    guard !Task.isCancelled else { break }
                    continuation.yield(event)
                }
                continuation.finish(throwing: stub.failure)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func recordStream(_ endpoint: Endpoint) -> StreamStub? {
        recordedEndpoints.append(endpoint)
        streamedPaths.append(endpoint.path)
        return streamRoutes[endpoint.path]
    }
    #endif

    public func sendData(_ endpoint: Endpoint) async throws -> Data {
        recordedEndpoints.append(endpoint)
        guard let stub = routes[endpoint.path] ?? fallback else {
            return Data()
        }
        switch stub {
        case .success(let data): return data
        case .failure(let error): throw error
        }
    }
}
#endif
