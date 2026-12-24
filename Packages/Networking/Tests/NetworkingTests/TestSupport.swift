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
        /// When set, the body is delivered as these chunks, one `didLoad` per
        /// chunk, in order (`body` is then ignored). A stream test uses it to
        /// put byte splits on the wire.
        var chunks: [Data]?
        /// When `false`, the load stays open after the last chunk: it ends only
        /// when the client cancels it (``stopLoadingCount``) or the test calls
        /// ``finishHeldLoad()``. More bytes go out through ``pushChunk(_:)``.
        var finishes: Bool
        /// When `true`, nothing is sent at all (no headers): the load is held.
        var silent: Bool

        init(
            statusCode: Int,
            body: Data = Data(),
            headers: [String: String] = [:],
            chunks: [Data]? = nil,
            finishes: Bool = true,
            silent: Bool = false
        ) {
            self.statusCode = statusCode
            self.body = body
            self.headers = headers
            self.chunks = chunks
            self.finishes = finishes
            self.silent = silent
        }
    }

    /// Returns the stub for the Nth request, or throws a `URLError` to simulate
    /// a transport failure.
    static var responder: (@Sendable (Int) throws -> Stub)? {
        get { stateLock.withLock { currentResponder } }
        set { stateLock.withLock { currentResponder = newValue } }
    }
    /// Requests seen so far, in order (for asserting URLs and headers).
    static var recordedRequests: [URLRequest] { stateLock.withLock { requests } }

    static func reset() {
        stateLock.withLock {
            currentResponder = nil
            requests = []
            heldLoad = nil
            stopCount = 0
        }
    }

    // The responder, the requests seen, a held (unfinished) load, and how many
    // loads the client cancelled. Locked: the URL loading thread uses them while
    // the test thread does.
    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var currentResponder: (@Sendable (Int) throws -> Stub)?
    nonisolated(unsafe) private static var requests: [URLRequest] = []
    nonisolated(unsafe) private static var heldLoad: (load: StubURLProtocol, thread: Thread)?
    nonisolated(unsafe) private static var stopCount = 0

    /// How many loads the client stopped (`stopLoading`), i.e. URL tasks cancelled.
    static var stopLoadingCount: Int { stateLock.withLock { stopCount } }

    /// Sends more bytes on the held load (a stub with `finishes: false`), on the
    /// thread that started it, as `URLProtocol` requires.
    static func pushChunk(_ data: Data) {
        guard let held = stateLock.withLock({ heldLoad }) else { return }
        held.load.perform(#selector(deliverChunk(_:)), on: held.thread, with: data as NSData, waitUntilDone: true)
    }

    /// Ends the held load normally.
    static func finishHeldLoad() {
        guard let held = stateLock.withLock({ heldLoad }) else { return }
        held.load.perform(#selector(finishLoad), on: held.thread, with: nil, waitUntilDone: true)
    }

    @objc private func deliverChunk(_ data: NSData) {
        guard !isStopped else { return }
        client?.urlProtocol(self, didLoad: data as Data)
    }

    @objc private func finishLoad() {
        guard !isStopped else { return }
        client?.urlProtocolDidFinishLoading(self)
    }

    private var isStopped: Bool {
        Self.stateLock.withLock { Self.heldLoad?.load !== self }
    }

    static var requestCount: Int { recordedRequests.count }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let index = Self.stateLock.withLock {
            Self.requests.append(request)
            return Self.requests.count - 1
        }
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
            if stub.silent || !stub.finishes {
                Self.stateLock.withLock { Self.heldLoad = (self, Thread.current) }
            }
            if stub.silent { return }
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            for chunk in stub.chunks ?? [stub.body] {
                client?.urlProtocol(self, didLoad: chunk)
            }
            if stub.finishes {
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        Self.stateLock.withLock {
            Self.stopCount += 1
            if Self.heldLoad?.load === self { Self.heldLoad = nil }
        }
    }
}

// MARK: - Fake token provider

/// A configurable ``TokenProviding`` for tests. Tracks all provider calls so
/// the refresh/retry, step-up, and error-notification paths can be observed.
actor FakeTokenProvider: TokenProviding {
    private var token: String?
    private(set) var refreshCount = 0
    private(set) var stepUpCount = 0
    private(set) var reportedErrors: [AppError] = []
    /// The token each token-bound refresh was asked to replace, in order.
    private(set) var rejectedTokens: [String] = []
    /// Tokens the server accepted (`authenticatedRequestSucceeded(with:)`), in order.
    private(set) var acceptedTokens: [String] = []
    private let refreshedToken: String
    private let stepUpShouldFail: Bool
    /// When set, `validToken()` serves these first, one per call (a request that
    /// acquired a token before an earlier refresh replaced it).
    private var scriptedTokens: [String]
    /// When `true`, a token-bound refresh for a token that is no longer current
    /// returns the current token without refreshing (the provider half of STAGGER).
    private let skipsRefreshForReplacedToken: Bool
    /// When set, `validToken()` throws it (a non-`AppError` token-acquisition failure).
    private let tokenError: (any Error)?

    init(
        token: String?,
        refreshedToken: String = "refreshed-token",
        stepUpShouldFail: Bool = false,
        scriptedTokens: [String] = [],
        skipsRefreshForReplacedToken: Bool = false,
        tokenError: (any Error)? = nil
    ) {
        self.token = token
        self.refreshedToken = refreshedToken
        self.stepUpShouldFail = stepUpShouldFail
        self.scriptedTokens = scriptedTokens
        self.skipsRefreshForReplacedToken = skipsRefreshForReplacedToken
        self.tokenError = tokenError
    }

    func validToken() async throws -> String? {
        if let tokenError { throw tokenError }
        if !scriptedTokens.isEmpty { return scriptedTokens.removeFirst() }
        return token
    }

    func refresh() async throws {
        refreshCount += 1
        token = refreshedToken
    }

    func refresh(replacing rejectedToken: String) async throws -> String {
        rejectedTokens.append(rejectedToken)
        if skipsRefreshForReplacedToken, let token, token != rejectedToken {
            return token
        }
        try await refresh()
        return refreshedToken
    }

    func authenticatedRequestSucceeded(with token: String) async {
        acceptedTokens.append(token)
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
    func currentRejectedTokens() -> [String] { rejectedTokens }
    func currentAcceptedTokens() -> [String] { acceptedTokens }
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

/// A clock that moves only when the test calls ``advance(by:)``. A sleeper
/// wakes once `now` reaches its deadline, or throws when its task is cancelled.
/// Stream tests use it to fire the no-bytes timeout and the overall ceiling
/// deterministically, with no real time passing.
final class ManualClock: Clock, @unchecked Sendable {
    typealias Instant = FakeInstant

    private struct Sleeper {
        let deadline: FakeInstant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var _now = FakeInstant(offset: .zero)
    private var sleepers: [UInt64: Sleeper] = [:]
    private var cancelled: Set<UInt64> = []
    private var nextID: UInt64 = 0

    var now: FakeInstant { lock.withLock { _now } }
    var minimumResolution: Duration { .zero }

    /// How many tasks are currently suspended in `sleep`.
    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func advance(by duration: Duration) {
        let woken: [Sleeper] = lock.withLock {
            _now = _now.advanced(by: duration)
            let due = sleepers.filter { $0.value.deadline <= _now }
            due.keys.forEach { sleepers[$0] = nil }
            return Array(due.values)
        }
        woken.forEach { $0.continuation.resume() }
    }

    func sleep(until deadline: FakeInstant, tolerance: Duration?) async throws {
        let id: UInt64 = lock.withLock {
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = lock.withLock {
                    if cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if deadline <= _now { return .success(()) }
                    sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let sleeper: Sleeper? = lock.withLock {
                guard let sleeper = sleepers.removeValue(forKey: id) else {
                    cancelled.insert(id)
                    return nil
                }
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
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
