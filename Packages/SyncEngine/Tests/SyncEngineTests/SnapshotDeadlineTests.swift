import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// W4-SESSION-NETWORK red-team R (CLAMP, CL-080, Invariant 21): one row's
// dispatch, every retry and wait included, ends at D
// (`SyncEngine.snapshotDispatchDeadline`, 120 s on the injected clock); the row
// is recorded retryable and the pass goes on to other streams.

/// book-1's dispatch consumes clock time far past D and then fails retryably
/// (so without D its three attempts would hold the pass for ~3000 s); every
/// other dispatch applies and records when, on the clock, it ran.
private actor SlowFirstStreamClient: APIClientProtocol {
    private let clock: BudgetManualClock
    private(set) var slowCalls = 0
    private(set) var otherDispatchTimes: [Duration] = []

    init(clock: BudgetManualClock) { self.clock = clock }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if endpoint.path.contains("book-1") {
            slowCalls += 1
            try await clock.sleep(until: clock.now.advanced(by: .seconds(1_000)), tolerance: nil)
            throw AppError.offline
        }
        otherDispatchTimes.append(clock.now.offset)
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
}

@Suite("Snapshot dispatch deadline", .serialized, .timeLimit(.minutes(1)))
struct SnapshotDeadlineTests {
    @Test("the first row's dispatch outlives D; the pass records it retryable at D and dispatches the independent second row in the same pass")
    @MainActor
    func deadlineFreesThePass() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "slow", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        insertBudgetCursor(id: "independent", bookID: "book-2", createdAt: Date(timeIntervalSince1970: 2_000), in: context)
        try context.save()
        let clock = BudgetManualClock()
        let client = SlowFirstStreamClient(clock: clock)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        #expect(SyncEngine.snapshotDispatchDeadline == .seconds(120))
        #expect(SyncEngine.snapshotDispatchDeadline > RetryAfterPolicy.ceiling)
        #expect(await client.otherDispatchTimes == [SyncEngine.snapshotDispatchDeadline])
        #expect(await client.slowCalls == 1)
        let slow = try #require(fetchBudgetRow("slow", from: context))
        #expect(slow.status == .failed)
        #expect(slow.lastError == MutationFailureCode.deadlineExceeded.rawValue)
        #expect(slow.attemptCount == 1)
        #expect(fetchBudgetRow("independent", from: context) == nil, "applied and removed")
    }

    @Test("a dispatch that finishes inside D is untouched by it")
    @MainActor
    func fastDispatchIgnoresTheDeadline() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "fast", bookID: "book-2", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        try context.save()
        let clock = BudgetManualClock()
        let client = SlowFirstStreamClient(clock: clock)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        #expect(await client.otherDispatchTimes == [.zero])
        #expect(fetchBudgetRow("fast", from: context) == nil)
        #expect(clock.sleeperCount == 0, "the deadline sleeper was cancelled with the race")
    }
}

// W4-SESSION-NETWORK red-team P, the outbox half (THROTTLE, Invariant 19: "the
// outbox honours it"). The deployed 503 `throttled` (`~/cf-wt/backend-ref` @
// ef6f6a7ee, `app/app/api/book/_lib/http.ts:284-297`):
//   const res = bookErr(req, 503, "throttled", "The service is temporarily busy. Please retry.", undefined, requestId);
//   res.headers.set("Retry-After", String(throttle.retryAfterSeconds));
// with `retryAfterSeconds: 1` (`_lib/aws-retryable-error-core.ts:45, :54, :64`).
// The real `APIClient` never replays the write; the outbox's own retry waits the
// server's 1 s, not its 500 ms backoff.

private struct ThrottleTokenProvider: TokenProviding {
    func validToken() async throws -> String? { "token-account-a" }
    func refresh() async throws {}
    func stepUp() async throws {}
    func reportSessionError(_ error: AppError) async {}
}

/// Answers the first request with the deployed 503 `throttled` and every later
/// one with a 200, recording the injected clock's time of each request.
private final class ThrottleOnceURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var clock: BudgetManualClock?
    nonisolated(unsafe) private static var times: [Duration] = []
    nonisolated(unsafe) private static var keys: [String?] = []

    static func reset(clock: BudgetManualClock) {
        lock.withLock { self.clock = clock; times = []; keys = [] }
    }

    static var requestTimes: [Duration] { lock.withLock { times } }
    static var idempotencyKeys: [String?] { lock.withLock { keys } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let index: Int = Self.lock.withLock {
            Self.times.append(Self.clock?.now.offset ?? .zero)
            Self.keys.append(request.value(forHTTPHeaderField: "Idempotency-Key"))
            return Self.times.count - 1
        }
        let throttled = index == 0
        let body = throttled
            ? #"{"error":{"code":"throttled","message":"The service is temporarily busy. Please retry.","requestId":"req-503"}}"#
            : "{}"
        var headers = ["Content-Type": "application/json"]
        if throttled { headers["Retry-After"] = "1" }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: throttled ? 503 : 200, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Polls `condition` on real time for up to 10 s (bounded: a regression fails, never hangs).
private func realTimeEventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

@Suite("Throttled write in the outbox", .serialized, .timeLimit(.minutes(1)))
struct ThrottledOutboxRetryTests {
    @Test("a write meeting 503 throttled with Retry-After: 1 is retried by the outbox after exactly 1 s, under the same idempotency key")
    @MainActor
    func outboxWaitsTheServersRetryAfter() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "throttled-row", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        try context.save()
        let clock = BudgetManualClock()
        ThrottleOnceURLProtocol.reset(clock: clock)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ThrottleOnceURLProtocol.self]
        let client = APIClient(
            baseURL: try #require(URL(string: "https://api.chapterflow.test/app/api")),
            tokenProvider: ThrottleTokenProvider(),
            session: URLSession(configuration: configuration),
            maxRetries: 3,
            retryBaseDelay: .milliseconds(300)
        )
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)
        let drained = BudgetCompletionFlag()
        let drain = Task {
            await engine.drainAndWait(userId: "account-a")
            await drained.markDone()
        }

        // The request rides a real URLSession, so the clock moves only once the
        // first answer is in and the outbox is waiting (the row's deadline plus
        // its retry wait); `driveToCompletion` could outrun the transport.
        #expect(await realTimeEventually { ThrottleOnceURLProtocol.requestTimes.count == 1 && clock.sleeperCount == 2 })
        #expect(clock.earliestDeadline == BudgetInstant(offset: .seconds(1)), "the outbox waits the server's Retry-After: 1")
        if let retryAt = clock.earliestDeadline { clock.advance(to: retryAt) }
        #expect(await realTimeEventually { await drained.isDone })
        drain.cancel()
        await drain.value

        #expect(ThrottleOnceURLProtocol.requestTimes == [.zero, .seconds(1)],
                "one request per outbox attempt, the second exactly the server's Retry-After later")
        #expect(ThrottleOnceURLProtocol.idempotencyKeys == ["throttled-row", "throttled-row"])
        #expect(fetchBudgetRow("throttled-row", from: context) == nil, "applied and removed")
    }
}
