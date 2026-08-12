import Foundation
@testable import RichNotificationCore

// MARK: - Intercepted transport

/// A scripted answer for `RecordingURLProtocol`.
struct StubbedRoute: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data

    /// A `302` naming `location` — the CDN-to-object-store hop that made the
    /// redirect bound necessary.
    static func redirect(to location: String) -> StubbedRoute {
        StubbedRoute(status: 302, headers: ["Location": location], body: Data())
    }

    static func png(_ data: Data) -> StubbedRoute {
        StubbedRoute(status: 200, headers: ["Content-Type": "image/png"], body: data)
    }
}

/// Answers requests from a script *below* `URLSession`, and records the URL of
/// every request `URLSession` actually starts.
///
/// Two properties make it the right harness for the redirect bound:
///
/// - **Nothing reaches the network.** `canInit` claims every request, so a host
///   that should never be contacted cannot be contacted even if the bound fails.
/// - **`startLoading` is the moment a socket would be opened**, so
///   `contactedHosts` is direct evidence of who the device talked to. A host
///   absent from that list was never reached.
final class RecordingURLProtocol: URLProtocol {

    private static let script = Script()

    /// Installs `routes` (keyed by absolute URL string) and clears the record.
    static func install(_ routes: [String: StubbedRoute]) {
        script.install(routes)
    }

    /// Every URL `URLSession` began loading, in order.
    static var startedURLs: [URL] { script.startedURLs }

    /// The hosts the device actually contacted, in order, de-duplicated
    /// consecutively so a retry cannot change the shape of an assertion.
    static var contactedHosts: [String] {
        startedURLs.compactMap(\.host).reduce(into: [String]()) { hosts, host in
            if hosts.last != host { hosts.append(host) }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.script.record(url)

        guard let route = Self.script.route(for: url),
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: route.status,
                  httpVersion: "HTTP/1.1",
                  headerFields: route.headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        if let location = route.headers["Location"], let target = URL(string: location) {
            var next = URLRequest(url: target)
            next.httpMethod = "GET"
            // Hands the hop up to `URLSession`, which asks the task delegate
            // whether to follow it. That question is the bound under test.
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // Then finish this load, exactly as the system HTTP protocol does:
            // if the delegate declines the hop, the 3xx response is what the
            // caller gets, and the task completes instead of stalling.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !route.body.isEmpty { client?.urlProtocol(self, didLoad: route.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// The shared script. `URLProtocol` instances are made by the system, so the
    /// routes and the record have to live outside them.
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [String: StubbedRoute] = [:]
        private var started: [URL] = []

        func install(_ routes: [String: StubbedRoute]) {
            lock.lock()
            defer { lock.unlock() }
            self.routes = routes
            started.removeAll()
        }

        func record(_ url: URL) {
            lock.lock()
            defer { lock.unlock() }
            started.append(url)
        }

        func route(for url: URL) -> StubbedRoute? {
            lock.lock()
            defer { lock.unlock() }
            return routes[url.absoluteString]
        }

        var startedURLs: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return started
        }
    }
}

/// A `RichMediaByteSource` that runs the **shipping** transport against the
/// intercepted protocol, so the loader's behaviour is measured on the real fetch
/// path rather than on a stand-in.
struct InterceptedTransport: RichMediaByteSource {
    let budget: RichMediaBudget

    func open(_ request: URLRequest) async throws -> RichMediaByteStream {
        let configuration = RichMediaTransport.sessionConfiguration(budget: budget)
        configuration.protocolClasses = [RecordingURLProtocol.self]
        return try await RichMediaTransport.fetch(
            request,
            budget: budget,
            session: URLSession(configuration: configuration)
        )
    }
}

// MARK: - Producer accounting

/// Counts the bytes a producer actually pulled from its source.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// A finite byte sequence that records how many bytes were pulled from it.
///
/// Finite by construction, so a test that exercises it can fail — never hang —
/// if the bound under test stops holding.
struct CountingByteSequence: AsyncSequence, Sendable {
    typealias Element = UInt8

    let available: Int
    let pulled: ByteCounter

    struct Iterator: AsyncIteratorProtocol {
        let available: Int
        let pulled: ByteCounter
        var produced = 0

        mutating func next() async -> UInt8? {
            guard produced < available else { return nil }
            produced += 1
            pulled.increment()
            return 0x2A
        }
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(available: available, pulled: pulled)
    }
}

/// A byte source whose body is produced by the shipping bounded pump, so the
/// producer bound can be asserted through `BoundedRichMediaLoader`.
struct BoundedProducerSource: RichMediaByteSource {
    let head: RichMediaResponseHead
    let available: Int
    let chunkSize: Int
    let maxByteCount: Int
    let pulled: ByteCounter

    func open(_ request: URLRequest) async throws -> RichMediaByteStream {
        let sequence = CountingByteSequence(available: available, pulled: pulled)
        let chunkSize = chunkSize
        let maxByteCount = maxByteCount
        return RichMediaByteStream(
            head: head,
            body: {
                RichMediaTransport.boundedChunks(
                    from: sequence,
                    chunkSize: chunkSize,
                    maxByteCount: maxByteCount
                )
            }
        )
    }
}

/// A one-shot box a `@Sendable` completion handler can write to, so a delegate
/// callback can be asserted without a continuation that could strand the test.
final class CapturedRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URLRequest?
    private var called = false

    func capture(_ request: URLRequest?) {
        lock.lock()
        stored = request
        called = true
        lock.unlock()
    }

    var wasCalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return called
    }

    var request: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
