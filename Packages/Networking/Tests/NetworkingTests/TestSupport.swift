import CoreKit
import Foundation
@testable import Networking

// MARK: - Stubbed URLProtocol

/// A `URLProtocol` that serves canned responses and records every request.
///
/// Responses are provided by an index-based `responder` closure so a test can
/// return a *sequence* of outcomes (e.g. 401 then 200) to exercise the
/// refresh/retry and backoff paths. The `NetworkingTests` suite is `.serialized`
/// so these process-wide statics never race across tests.
final class StubURLProtocol: URLProtocol {
    struct Stub {
        var statusCode: Int
        var body: Data
        var headers: [String: String]

        init(statusCode: Int, body: Data = Data(), headers: [String: String] = [:]) {
            self.statusCode = statusCode
            self.body = body
            self.headers = headers
        }
    }

    /// Returns the stub for the Nth request, or throws a `URLError` to simulate
    /// a transport failure.
    nonisolated(unsafe) static var responder: (@Sendable (Int) throws -> Stub)?
    /// Requests seen so far, in order (for asserting URLs and headers).
    nonisolated(unsafe) static var recordedRequests: [URLRequest] = []

    static func reset() {
        responder = nil
        recordedRequests = []
    }

    static var requestCount: Int { recordedRequests.count }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let index = Self.recordedRequests.count
        Self.recordedRequests.append(request)
        guard let responder = Self.responder else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let stub = try responder(index)
            let http = HTTPURLResponse(
                url: request.url!,
                statusCode: stub.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            )!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Fake token provider

/// A configurable ``TokenProviding`` for tests. Tracks all provider calls so
/// the refresh/retry, step-up, and error-notification paths can be observed.
actor FakeTokenProvider: TokenProviding {
    private var token: String?
    private(set) var refreshCount = 0
    private(set) var stepUpCount = 0
    private(set) var reportedErrors: [AppError] = []
    private let refreshedToken: String
    private let stepUpShouldFail: Bool

    init(
        token: String?,
        refreshedToken: String = "refreshed-token",
        stepUpShouldFail: Bool = false
    ) {
        self.token = token
        self.refreshedToken = refreshedToken
        self.stepUpShouldFail = stepUpShouldFail
    }

    func validToken() async throws -> String? { token }

    func refresh() async throws {
        refreshCount += 1
        token = refreshedToken
    }

    func stepUp() async throws {
        stepUpCount += 1
        if stepUpShouldFail { throw AppError.unauthenticated }
        token = "stepped-up-token"
    }

    func reportSessionError(_ error: AppError) async {
        reportedErrors.append(error)
    }

    func currentRefreshCount() -> Int { refreshCount }
    func currentStepUpCount() -> Int { stepUpCount }
    func currentReportedErrors() -> [AppError] { reportedErrors }
}

// MARK: - Helpers

enum TestFactory {
    /// A URLSession wired to the stubbed protocol.
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// An APIClient backed by the stubbed session and a deterministic fake
    /// clock (no real time passes; backoff sleeps are recorded, not awaited).
    static func client(
        token: String? = "initial-token",
        maxRetries: Int = 3,
        retryBaseDelay: Duration = .zero,
        clock: any Clock<Duration> = FakeClock()
    ) -> (APIClient, FakeTokenProvider) {
        let provider = FakeTokenProvider(token: token)
        let client = APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: provider,
            session: session(),
            maxRetries: maxRetries,
            retryBaseDelay: retryBaseDelay,
            clock: clock
        )
        return (client, provider)
    }

    /// An APIClient wired with an observer (for breadcrumb/observer tests).
    static func clientWithObserver(
        observer: any APIClientObserver,
        token: String? = "initial-token",
        maxRetries: Int = 0,
        retryBaseDelay: Duration = .zero,
        clock: any Clock<Duration> = FakeClock()
    ) -> (APIClient, FakeTokenProvider) {
        let provider = FakeTokenProvider(token: token)
        let client = APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: provider,
            session: session(),
            observer: observer,
            maxRetries: maxRetries,
            retryBaseDelay: retryBaseDelay,
            clock: clock
        )
        return (client, provider)
    }

    /// Encodes an API error envelope body.
    static func errorEnvelope(
        code: String,
        message: String = "Something went wrong.",
        requestId: String? = "req-123",
        reauth: Bool? = nil
    ) -> Data {
        var error: [String: Any] = ["code": code, "message": message]
        if let requestId { error["requestId"] = requestId }
        if let reauth { error["details"] = ["reauth": reauth] }
        return try! JSONSerialization.data(withJSONObject: ["error": error])
    }
}

// MARK: - Spy observer

/// Records all ``APIClientObserver`` callbacks without side effects.
final class SpyAPIClientObserver: APIClientObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [APIRequestObservation] = []
    private var _captureCount = 0

    var events: [APIRequestObservation] { lock.withLock { _events } }
    var captureCount: Int { lock.withLock { _captureCount } }

    func captureContext() -> APIObservationContext {
        lock.withLock { _captureCount += 1 }
        return APIObservationContext()
    }

    func record(_ event: APIRequestObservation) {
        lock.withLock { _events.append(event) }
    }
}

/// A `Duration`-offset instant shared by the test clocks below.
struct FakeInstant: InstantProtocol {
    var offset: Duration
    func advanced(by duration: Duration) -> FakeInstant { FakeInstant(offset: offset + duration) }
    func duration(to other: FakeInstant) -> Duration { other.offset - offset }
    static func < (lhs: FakeInstant, rhs: FakeInstant) -> Bool { lhs.offset < rhs.offset }
}

/// A deterministic, non-suspending `Clock` for retry/backoff/timeout tests.
///
/// `sleep(for:)` records the requested duration and advances logical `now`
/// immediately — no real time passes, so a fake-clock test proving the exact
/// backoff schedule and overall-timeout firing runs instantly and reliably.
/// An optional `onSleep` hook (indexed by backoff number) can inject
/// `CancellationError` to model cancellation arriving mid-backoff.
final class FakeClock: Clock, @unchecked Sendable {
    typealias Instant = FakeInstant

    private let lock = NSLock()
    private var _now = FakeInstant(offset: .zero)
    private var _recorded: [Duration] = []
    private let onSleep: (@Sendable (Int) throws -> Void)?

    init(onSleep: (@Sendable (Int) throws -> Void)? = nil) {
        self.onSleep = onSleep
    }

    var now: FakeInstant { lock.withLock { _now } }
    var minimumResolution: Duration { .zero }

    /// The durations passed to `sleep(for:)`, in order — the observed schedule.
    var recordedSleeps: [Duration] { lock.withLock { _recorded } }

    func sleep(until deadline: FakeInstant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        let index: Int = lock.withLock {
            let idx = _recorded.count
            _recorded.append(_now.duration(to: deadline))
            _now = deadline
            return idx
        }
        try onSleep?(index)
        try Task.checkCancellation()
    }
}

/// Deterministic monotonic time source for per-attempt duration assertions:
/// every `now` read advances by a fixed `step`, so an attempt measures exactly
/// one step of elapsed time. `sleep` is a no-op (these tests don't retry).
final class SteppingObservationClock: Clock, @unchecked Sendable {
    typealias Instant = FakeInstant

    private let lock = NSLock()
    private let step: Duration
    private var _now = FakeInstant(offset: .zero)

    init(step: Duration = .milliseconds(25)) {
        self.step = step
    }

    var now: FakeInstant {
        lock.withLock {
            defer { _now = _now.advanced(by: step) }
            return _now
        }
    }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: FakeInstant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
    }
}

// MARK: - Sample decodable models

struct SessionResponse: Decodable, Sendable, Equatable {
    let loggedIn: Bool
}

struct BooksResponse: Decodable, Sendable, Equatable {
    let books: [String]
}

struct ChapterResponse: Decodable, Sendable, Equatable {
    let chapter: String
}

extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}
