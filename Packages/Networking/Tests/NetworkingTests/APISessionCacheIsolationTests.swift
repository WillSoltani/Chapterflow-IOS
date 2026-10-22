import Foundation
import Network
import Testing
import CoreKit
@testable import Networking

/// Private authenticated GETs are never answered from a local cache, within one
/// account or across an A→B switch on the same session
/// (CR2-networking-auth-core-06, invariant 14, red-team L).
///
/// The origin answers like the deployed chapter route,
/// `app/app/api/book/books/[bookId]/chapters/[chapterNumber]/route.ts:86-89`:
/// ```
/// response.headers.set(
///   "Cache-Control",
///   "private, max-age=300, stale-while-revalidate=600"
/// );
/// ```
/// `private` permits a client cache. The proof is measured at a real loopback
/// HTTP/1.1 origin, because a `URLProtocol` stub is asked for every request
/// whatever `URLCache` holds (`APIClientCacheBypassTests`), so it cannot show a
/// cache answering. The origin's response is offered for storage
/// (`cacheStoragePolicy` `.allowed` is what a cacheable `private, max-age`
/// response gets); only the API session configuration decides whether it is read.
@Suite("API session — private GETs reach the transport", .serialized)
struct APISessionCacheIsolationTests {

    private struct Served: Decodable, Sendable {
        let served: Int
    }

    private static func client(
        _ origin: PrivateRouteOrigin,
        token: String,
        session: URLSession
    ) throws -> APIClient {
        let base = try #require(URL(string: "http://127.0.0.1:\(origin.port)/app/api"))
        return APIClient(
            baseURL: base,
            tokenProvider: FakeTokenProvider(token: token),
            session: session,
            maxRetries: 0,
            retryBaseDelay: .zero
        )
    }

    @Test("the production configuration has no URLCache and never reads local cache data")
    func productionConfigurationHasNoCache() {
        let configuration = APIURLSessionConfiguration.make()
        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(APIURLSessionConfiguration.sharedSession.configuration.urlCache == nil)
    }

    @Test("an APIClient built without a session uses the no-cache API session, never URLSession.shared")
    func defaultClientSessionHasNoCache() async throws {
        let base = try #require(URL(string: "https://api.chapterflow.test/app/api"))
        let byURL = APIClient(baseURL: base, tokenProvider: FakeTokenProvider(token: "t"))
        let byConfig = APIClient(
            config: AppConfig(
                apiBaseURL: "https://api.chapterflow.test/app/api",
                cognitoRegion: "us-east-1",
                cognitoUserPoolID: "us-east-1_ChapterFlowTests",
                cognitoClientID: "chapterflowtestsclient12345",
                cognitoDomain: "auth.chapterflow.test"
            ),
            tokenProvider: FakeTokenProvider(token: "t")
        )
        for client in [byURL, byConfig] {
            let session = await client.session
            #expect(session === APIURLSessionConfiguration.sharedSession)
            #expect(session !== URLSession.shared)
            #expect(session.configuration.urlCache == nil)
        }
    }

    @Test("cookie handling is the shared session's (cf_device keeps riding the API session)")
    func cookieHandlingIsUnchanged() {
        let configuration = APIURLSessionConfiguration.make()
        let shared = URLSession.shared.configuration
        #expect(configuration.httpCookieStorage === shared.httpCookieStorage)
        #expect(configuration.httpShouldSetCookies == shared.httpShouldSetCookies)
        #expect(configuration.httpCookieAcceptPolicy == shared.httpCookieAcceptPolicy)
    }

    @Test("two identical private GETs for one account both reach the origin")
    func repeatGetForOneAccountReachesOrigin() async throws {
        let origin = try await PrivateRouteOrigin.start()
        defer { origin.stop() }
        let session = URLSession(configuration: APIURLSessionConfiguration.make())
        let client = try Self.client(origin, token: "token-account-a", session: session)

        let first: Served = try await client.send(Endpoints.getChapter(bookId: "shared-book", n: 1))
        let second: Served = try await client.send(Endpoints.getChapter(bookId: "shared-book", n: 1))

        #expect(first.served == 1)
        #expect(second.served == 2, "a cached first body must never be returned")
        #expect(origin.requestCount == 2)
    }

    @Test("the same private GET for A then B on one session reaches the origin twice, each with its own bearer")
    func accountSwitchNeverServesTheOtherAccountsBody() async throws {
        let origin = try await PrivateRouteOrigin.start()
        defer { origin.stop() }
        // One shared session, two account-bound clients: exactly how
        // `LiveAPIClientFactory` builds every account scope.
        let session = URLSession(configuration: APIURLSessionConfiguration.make())
        let accountA = try Self.client(origin, token: "token-account-a", session: session)
        let accountB = try Self.client(origin, token: "token-account-b", session: session)

        let forA: Served = try await accountA.send(Endpoints.getChapter(bookId: "shared-book", n: 1))
        let forB: Served = try await accountB.send(Endpoints.getChapter(bookId: "shared-book", n: 1))

        #expect(forA.served == 1)
        #expect(forB.served == 2, "B must never be answered with A's cached chapter")
        #expect(origin.requestCount == 2)
        #expect(origin.authorizations == ["Bearer token-account-a", "Bearer token-account-b"])
    }
}

// MARK: - Loopback origin with the chapter route's private cache header

/// A minimal HTTP/1.1 origin bound to 127.0.0.1. Each request gets
/// `{"served": n}` with the deployed chapter route's `Cache-Control`, and the
/// origin records the `Authorization` header it received.
final class PrivateRouteOrigin: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "chapterflow.tests.private-route-origin")
    private let lock = NSLock()
    private var served = 0
    private var receivedAuthorizations: [String] = []
    private(set) var port: UInt16 = 0

    var requestCount: Int { lock.withLock { served } }
    var authorizations: [String] { lock.withLock { receivedAuthorizations } }

    private init(listener: NWListener) {
        self.listener = listener
    }

    static func start() async throws -> PrivateRouteOrigin {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let origin = PrivateRouteOrigin(listener: try NWListener(using: parameters))
        origin.listener.newConnectionHandler = { [origin] connection in origin.serve(connection) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = PrivateRouteOnce()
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
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                respond(connection, head: String(bytes: buffer[..<end.lowerBound], encoding: .utf8) ?? "")
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receiveHead(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, head requestHead: String) {
        let authorization = requestHead
            .components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("authorization:") }
            .map { String($0.dropFirst("authorization:".count)).trimmingCharacters(in: .whitespaces) } ?? ""
        let number = lock.withLock { () -> Int in
            served += 1
            receivedAuthorizations.append(authorization)
            return served
        }
        let body = Data("{\"served\":\(number)}".utf8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/json\r\n"
            + "Cache-Control: private, max-age=300, stale-while-revalidate=600\r\n"
            + "Date: \(formatter.string(from: Date()))\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// Resumes a continuation at most once from a callback that can fire repeatedly.
private final class PrivateRouteOnce: @unchecked Sendable {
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
