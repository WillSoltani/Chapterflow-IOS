import Foundation
import Network
import Testing
import CoreKit
@testable import Networking

/// A user's refresh of a public, max-age route reaches the origin
/// (CR1-thin-feature-correctness-07, invariant 16).
///
/// `GET /book/books` is served `Cache-Control: public, max-age=3600,
/// stale-while-revalidate=86400` (`~/cf-wt/backend-ref/app/app/api/book/books/route.ts:16-23`),
/// and the app's `APIClient` uses `URLSession.shared`, whose `URLCache` answers
/// a repeat GET inside that hour itself. This is measured here at the transport:
/// a real HTTP/1.1 origin on the loopback interface counts what reaches it. A
/// `URLProtocol` stub cannot prove it, because a custom protocol owns caching
/// itself and is asked for every request whatever `URLCache` holds.
@Suite("APIClient — cache-bypassing send reaches the transport")
struct APIClientCacheBypassTests {

    private struct Served: Decodable, Sendable {
        let served: Int
    }

    /// A session configured like `URLSession.shared` (default configuration,
    /// protocol cache policy), with a private in-memory cache so runs never share
    /// state.
    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 4_000_000, diskCapacity: 0)
        configuration.requestCachePolicy = .useProtocolCachePolicy
        return URLSession(configuration: configuration)
    }

    private static func client(_ origin: LoopbackOrigin) throws -> APIClient {
        let base = try #require(URL(string: "http://127.0.0.1:\(origin.port)/app/api"))
        return APIClient(
            baseURL: base,
            tokenProvider: FakeTokenProvider(token: nil),
            session: session(),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
    }

    @Test("a repeat catalog GET inside max-age is answered by URLCache: the origin sees one request")
    func plainSendIsAnsweredByURLCache() async throws {
        let origin = try await LoopbackOrigin.start()
        defer { origin.stop() }
        let client = try Self.client(origin)

        let first: Served = try await client.send(Endpoints.getBooks())
        let second: Served = try await client.send(Endpoints.getBooks())

        #expect(first.served == 1)
        #expect(second.served == 1, "the second body is the cached first one")
        #expect(origin.requestCount == 1, "URLCache answered the repeat GET; this is why refresh must bypass it")
    }

    @Test("with a primed URLCache the bypassing send reaches the transport")
    func bypassReachesTransport() async throws {
        let origin = try await LoopbackOrigin.start()
        defer { origin.stop() }
        let client = try Self.client(origin)

        let primed: Served = try await client.send(Endpoints.getBooks())
        #expect(primed.served == 1)

        let refreshed: Served = try await client.sendBypassingCache(Endpoints.getBooks())

        #expect(origin.requestCount == 2, "the refresh must reach the origin, not the cache")
        #expect(refreshed.served == 2, "the refresh returns the origin's new answer")

        // The fresh response replaces the cached one for later cache-first reads.
        let after: Served = try await client.send(Endpoints.getBooks())
        #expect(after.served == 2)
        #expect(origin.requestCount == 2)
    }
}

// MARK: - Loopback origin

/// A minimal HTTP/1.1 origin bound to 127.0.0.1 only. Each request gets a JSON
/// body `{"served": n}` with the catalog route's cache headers, then the
/// connection closes.
final class LoopbackOrigin: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "chapterflow.tests.loopback-origin")
    private let lock = NSLock()
    private var served = 0
    private(set) var port: UInt16 = 0

    var requestCount: Int { lock.withLock { served } }

    private init(listener: NWListener) {
        self.listener = listener
    }

    static func start() async throws -> LoopbackOrigin {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let origin = LoopbackOrigin(listener: try NWListener(using: parameters))
        origin.listener.newConnectionHandler = { [origin] connection in origin.serve(connection) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()
            origin.listener.stateUpdateHandler = { [origin] state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume(returning: origin.listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if resumed.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            origin.listener.start(queue: origin.queue)
        }
        origin.port = port
        return origin
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHead(connection, buffer: Data())
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                respond(connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receiveHead(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection) {
        let number = lock.withLock { () -> Int in
            served += 1
            return served
        }
        let body = Data("{\"served\":\(number)}".utf8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let date = formatter.string(from: Date())
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/json\r\n"
            + "Cache-Control: public, max-age=3600, stale-while-revalidate=86400\r\n"
            + "Date: \(date)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// Resumes a continuation at most once from a callback that can fire repeatedly.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}
