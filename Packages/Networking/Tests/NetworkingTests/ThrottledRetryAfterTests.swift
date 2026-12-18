import CoreKit
import Foundation
import Testing
@testable import Networking

// W4-SESSION-NETWORK red-team P (THROTTLE) and the Networking half of Q (CLAMP).
//
// Fixture copied from the deployed route source, `~/cf-wt/backend-ref` @ ef6f6a7ee,
// `app/app/api/book/_lib/http.ts:284-297` (`withBookApiErrors`, AWS throttling):
//   const res = bookErr(req, 503, "throttled", "The service is temporarily busy. Please retry.", undefined, requestId);
//   res.headers.set("Retry-After", String(throttle.retryAfterSeconds));
// and `_lib/aws-retryable-error-core.ts:45, :54, :64` (`retryAfterSeconds: 1`).
private enum DeployedThrottle {
    static let message = "The service is temporarily busy. Please retry."

    static func stub(retryAfter: String = "1") -> StubURLProtocol.Stub {
        .init(
            statusCode: 503,
            body: TestFactory.errorEnvelope(code: "throttled", message: message, requestId: "req-503"),
            headers: ["Retry-After": retryAfter, "Content-Type": "application/json"]
        )
    }
}

private let throttleOKBody = Data(#"{"books":["after-throttle"]}"#.utf8)

extension NetworkingTests {
    @Test("a GET meeting 503 throttled retries once after exactly its 1 s Retry-After and succeeds")
    func throttledGETRetriesAfterRetryAfter() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index == 0 ? DeployedThrottle.stub() : .init(statusCode: 200, body: throttleOKBody)
        }
        let clock = FakeClock()
        let spy = SpyAPIClientObserver()
        let (client, _) = TestFactory.clientWithObserver(
            observer: spy,
            maxRetries: 3,
            retryBaseDelay: .milliseconds(300),
            clock: clock
        )

        let response: BooksResponse = try await client.send(Endpoints.getBooks())

        #expect(response.books == ["after-throttle"])
        #expect(StubURLProtocol.requestCount == 2)
        #expect(clock.recordedSleeps == [.seconds(1)])
        #expect(spy.events.count == 2)
        #expect(spy.events.map(\.attempt) == [1, 2])
        #expect(spy.events.map(\.statusCode) == [503, 200])
        #expect(spy.events.map(\.retryDisposition) == [.willRetry, .final])
    }

    @Test("a GET's throttled retries stay within the endpoint's retry count")
    func throttledGETStopsAtRetryBound() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in DeployedThrottle.stub() }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(maxRetries: 2, clock: clock)

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected the throttled failure")
        } catch let error as AppError {
            #expect(error.isServiceBusy)
            #expect(error.isRetryable)
        }

        #expect(StubURLProtocol.requestCount == 3)
        #expect(clock.recordedSleeps == [.seconds(1), .seconds(1)])
    }

    @Test(
        "a write meeting 503 throttled is never replayed and surfaces a retryable, busy failure",
        arguments: [HTTPMethod.post, .patch, .put, .delete]
    )
    func throttledWriteIsNotReplayed(method: HTTPMethod) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in DeployedThrottle.stub() }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(maxRetries: 3, clock: clock)

        let (result, retryDelay) = await ServiceBusyRetryAfter.capture { () async throws -> BooksResponse in
            try await client.send(Endpoint(method: method, path: "/me/notebook", requiresAuth: true))
        }
        #expect(retryDelay == .seconds(1), "the failure carries the server's Retry-After: 1 to whoever retries it")
        do {
            _ = try result.get()
            Issue.record("expected the throttled failure")
        } catch let error as AppError {
            #expect(error.isServiceBusy)
            #expect(error.isRetryable)
            #expect(error.clientRefusal == nil, "a throttled write may have applied: never a refusal")
            #expect(error.code == "throttled")
            let description = error.errorDescription ?? ""
            #expect(description == DeployedThrottle.message)
            #expect(!description.contains("going a little fast"))
            #expect(description.contains("busy"))
        }

        #expect(StubURLProtocol.requestCount == 1)
        #expect(clock.recordedSleeps.isEmpty)
    }

    @Test("a throttled envelope with no message still says the service is busy")
    func throttledFallbackCopySaysBusy() {
        let error = ErrorMapper.map(
            status: 503,
            data: TestFactory.errorEnvelope(code: "throttled", message: ""),
            retryAfter: 1
        )
        let description = error.errorDescription ?? ""
        #expect(error.isServiceBusy)
        #expect(description.contains("busy"))
        #expect(!description.contains("going a little fast"))
    }

    // MARK: - Q, Networking half (CLAMP)

    @Test("a 503 throttled with Retry-After: 86400 on a GET waits at most the ceiling C")
    func hostileRetryAfterIsClampedOnAGET() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index == 0 ? DeployedThrottle.stub(retryAfter: "86400") : .init(statusCode: 200, body: throttleOKBody)
        }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(maxRetries: 3, clock: clock)

        let response: BooksResponse = try await client.send(Endpoints.getBooks())

        #expect(response.books == ["after-throttle"])
        #expect(clock.recordedSleeps == [RetryAfterPolicy.ceiling])
        #expect(RetryAfterPolicy.ceiling == .seconds(60))
        #expect(StubURLProtocol.requestCount == 2)
    }

    @Test("a throttled write's Retry-After: 86400 reaches its retrier clamped to C; a missing header carries none")
    func throttledWriteRetryDelayIsClamped() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in DeployedThrottle.stub(retryAfter: "86400") }
        let (client, _) = TestFactory.client(maxRetries: 3, clock: FakeClock())

        let (_, hostile) = await ServiceBusyRetryAfter.capture { () async throws -> BooksResponse in
            try await client.send(Endpoint(method: .post, path: "/me/notebook", requiresAuth: true))
        }
        #expect(hostile == RetryAfterPolicy.ceiling)

        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(
                statusCode: 503,
                body: TestFactory.errorEnvelope(code: "throttled", message: DeployedThrottle.message, requestId: "req-503"),
                headers: ["Content-Type": "application/json"]
            )
        }
        let (_, missing) = await ServiceBusyRetryAfter.capture { () async throws -> BooksResponse in
            try await client.send(Endpoint(method: .post, path: "/me/notebook", requiresAuth: true))
        }
        #expect(missing == nil)
        #expect(StubURLProtocol.requestCount == 1)
    }

    @Test(
        "a malformed throttled Retry-After falls back to exponential backoff",
        arguments: ["later", "-1", "nan", "inf"]
    )
    func malformedThrottledRetryAfterUsesBackoff(value: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index == 0 ? DeployedThrottle.stub(retryAfter: value) : .init(statusCode: 200, body: throttleOKBody)
        }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(maxRetries: 3, retryBaseDelay: .milliseconds(300), clock: clock)

        let _: BooksResponse = try await client.send(Endpoints.getBooks())

        #expect(clock.recordedSleeps == [.milliseconds(300)])
    }
}

/// Test support (never in Sources, Invariant 24): runs `operation` inside a
/// fresh ``ServiceBusyRetryAfter/Sink``, as `withAsyncRetry` binds one per
/// attempt, and returns its result with the honoured wait it recorded.
extension ServiceBusyRetryAfter {
    static func capture<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> T
    ) async -> (result: Result<T, Error>, wait: Duration?) {
        let local = Sink()
        do {
            let value = try await $sink.withValue(local) { try await operation() }
            return (.success(value), local.wait)
        } catch {
            return (.failure(error), local.wait)
        }
    }
}
