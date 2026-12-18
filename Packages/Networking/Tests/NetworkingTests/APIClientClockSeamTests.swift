import CoreKit
import Foundation
import Testing
@testable import Networking

// AMEND-NET-02 adversarial acceptance. These replace the generic AC-1 with
// fake-clock proofs: the exact backoff schedule, the overall-timeout firing,
// retry-only-for-transient classification, cancellation mid-backoff, and a
// stale completion that cannot commit after cancellation. Every timing fact is
// read from the injected `Clock`, so no real time passes and the schedule is
// asserted directly rather than merely counting attempts.
extension NetworkingTests {

    // MARK: - Exact backoff schedule

    @Test("transient GET backoff follows the exact bounded exponential schedule")
    func backoffScheduleIsExactExponentialAndBounded() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in throw URLError(.timedOut) }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(
            maxRetries: 3,
            retryBaseDelay: .milliseconds(300),
            clock: clock
        )
        // No overall ceiling so the schedule runs to the retry bound.
        let endpoint = clockEndpoint(
            method: .get,
            retryPolicy: .boundedTransientRead(maxRetries: 3),
            overallDeadline: nil
        )

        do {
            let _: BooksResponse = try await client.send(endpoint)
            Issue.record("expected .offline after exhausting retries")
        } catch let error as AppError {
            #expect(error == .offline)
        }

        // base·2^0, base·2^1, base·2^2 — the gaps between the 4 attempts.
        #expect(clock.recordedSleeps == [
            .milliseconds(300),
            .milliseconds(600),
            .milliseconds(1200),
        ])
        #expect(StubURLProtocol.requestCount == 4)
        // The injected clock advanced by the full schedule and nothing more.
        #expect(clock.now.offset == .milliseconds(2100))
    }

    // MARK: - Overall timeout firing

    @Test("overall deadline fires and stops retrying before the retry bound")
    func overallDeadlineFiresBeforeRetryBound() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in throw URLError(.timedOut) }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(
            maxRetries: 3,
            retryBaseDelay: .milliseconds(300),
            clock: clock
        )
        // Ceiling crosses after the second backoff (300 + 600 = 900 ≥ 700),
        // so the third failure becomes terminal instead of a fourth attempt.
        let endpoint = clockEndpoint(
            method: .get,
            retryPolicy: .boundedTransientRead(maxRetries: 3),
            overallDeadline: .milliseconds(700)
        )

        do {
            let _: BooksResponse = try await client.send(endpoint)
            Issue.record("expected .offline once the deadline fired")
        } catch let error as AppError {
            #expect(error == .offline)
        }

        // 3 attempts, not the 4 the retry bound alone would allow.
        #expect(StubURLProtocol.requestCount == 3)
        #expect(clock.recordedSleeps == [.milliseconds(300), .milliseconds(600)])
    }

    @Test("no deadline reaches the full retry bound (deadline is the only difference)")
    func withoutDeadlineFullRetryBoundIsReached() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in throw URLError(.timedOut) }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(
            maxRetries: 3,
            retryBaseDelay: .milliseconds(300),
            clock: clock
        )
        let endpoint = clockEndpoint(
            method: .get,
            retryPolicy: .boundedTransientRead(maxRetries: 3),
            overallDeadline: nil
        )

        do {
            let _: BooksResponse = try await client.send(endpoint)
            Issue.record("expected .offline")
        } catch let error as AppError {
            #expect(error == .offline)
        }

        #expect(StubURLProtocol.requestCount == 4)
    }

    // MARK: - Retry only for transient failures

    @Test("verifier_unavailable GET retries on the injected clock schedule")
    func verifierUnavailableRetriesOnClock() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            if index < 2 {
                return .init(
                    statusCode: 503,
                    body: TestFactory.errorEnvelope(code: "verifier_unavailable")
                )
            }
            return .init(statusCode: 200, body: #"{"books":["ok"]}"#.data(using: .utf8)!)
        }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(
            maxRetries: 3,
            retryBaseDelay: .milliseconds(300),
            clock: clock
        )

        let response: BooksResponse = try await client.send(Endpoints.getBooks())

        #expect(response.books == ["ok"])
        #expect(StubURLProtocol.requestCount == 3)
        #expect(clock.recordedSleeps == [.milliseconds(300), .milliseconds(600)])
    }

    @Test(
        "non-transient HTTP status never retries",
        arguments: [
            (404, "not_found"),
            (400, "invalid_input"),
            (500, "internal_error"),
        ]
    )
    func nonTransientStatusNeverRetries(status: Int, code: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: status, body: TestFactory.errorEnvelope(code: code))
        }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(maxRetries: 3, clock: clock)

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected an AppError for status \(status)")
        } catch is AppError {
            // Expected: a typed, non-destructive failure.
        }

        #expect(StubURLProtocol.requestCount == 1)
        #expect(clock.recordedSleeps.isEmpty)
    }

    @Test("decoding failure never retries")
    func decodingFailureNeverRetries() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"unexpected":"shape"}"#.data(using: .utf8)!)
        }
        let clock = FakeClock()
        let (client, _) = TestFactory.client(maxRetries: 3, clock: clock)

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected .decoding")
        } catch let error as AppError {
            #expect(error.code == "decoding")
        }

        #expect(StubURLProtocol.requestCount == 1)
        #expect(clock.recordedSleeps.isEmpty)
    }

    // MARK: - Cancellation mid-backoff

    @Test("cancellation arriving during backoff aborts cleanly without another attempt")
    func cancellationMidBackoffAbortsCleanly() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in throw URLError(.timedOut) }
        let spy = SpyAPIClientObserver()
        // Cancellation lands while the first backoff is in flight.
        let clock = FakeClock(onSleep: { index in
            if index == 0 { throw CancellationError() }
        })
        let (client, _) = TestFactory.clientWithObserver(
            observer: spy,
            maxRetries: 3,
            retryBaseDelay: .milliseconds(300),
            clock: clock
        )

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            // Expected: cancellation is distinct from failure.
        } catch {
            Issue.record("expected CancellationError, got \(type(of: error))")
        }

        #expect(StubURLProtocol.requestCount == 1)
        // The aborted attempt is recorded once, terminally — no willRetry dangles.
        #expect(spy.events.count == 1)
        #expect(spy.events.only?.outcome == .networkFailure)
        #expect(spy.events.only?.retryDisposition == .final)
    }

    // MARK: - Stale completion cannot commit

    @Test("a would-be-successful retry cannot commit after cancellation during backoff")
    func staleCompletionCannotCommitAfterCancel() async throws {
        StubURLProtocol.reset()
        // Attempt 1 fails transiently; attempt 2 *would* succeed with a value —
        // but cancellation during the backoff means attempt 2 never runs, so the
        // stale success can never be committed to the caller.
        StubURLProtocol.responder = { index in
            if index == 0 { throw URLError(.timedOut) }
            return .init(statusCode: 200, body: #"{"books":["stale-must-not-commit"]}"#.data(using: .utf8)!)
        }
        let clock = FakeClock(onSleep: { index in
            if index == 0 { throw CancellationError() }
        })
        let (client, _) = TestFactory.client(
            maxRetries: 3,
            retryBaseDelay: .milliseconds(300),
            clock: clock
        )

        var committed: BooksResponse?
        do {
            committed = try await client.send(Endpoints.getBooks())
            Issue.record("expected CancellationError, not a committed value")
        } catch is CancellationError {
            // Expected.
        }

        #expect(committed == nil)
        // The success-bearing second attempt never fired.
        #expect(StubURLProtocol.requestCount == 1)
    }
}

// MARK: - Local helpers

private func clockEndpoint(
    method: HTTPMethod,
    retryPolicy: EndpointReliabilityPolicy.RetryPolicy,
    overallDeadline: Duration?
) -> Endpoint {
    var endpoint = Endpoint(method: method, path: "/clock-seam", requiresAuth: false)
    endpoint.reliabilityPolicy = EndpointReliabilityPolicy(
        retryPolicy: retryPolicy,
        overallDeadline: overallDeadline
    )
    return endpoint
}
