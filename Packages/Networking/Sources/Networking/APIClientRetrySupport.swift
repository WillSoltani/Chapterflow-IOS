import Foundation
import CoreKit

struct APIClientObservationAttempt {
    let number: Int
    /// Monotonic elapsed time (since client creation) at which this attempt
    /// began, read from the injected clock.
    let started: Duration
    let context: APIObservationContext
}

struct APIClientRetryState {
    var backoffAttempt = 0
    var didRefreshToken = false
    var didStepUp = false
    /// `true` once the injected clock has advanced past the endpoint's overall
    /// ceiling; set per iteration so the next failure terminates instead of
    /// scheduling another HTTP-level (verifier) retry.
    var deadlineReached = false
}

enum APIClientTransportAttemptResult {
    case response(Data, HTTPURLResponse)
    case retry(nextBackoffAttempt: Int)
}

enum APIClientTerminalTransportFailurePolicy {
    case mapToOffline
    case preserveURLError
}

struct APIClientTransportRetryPlan {
    let backoffAttempt: Int
    let retryLimit: Int
    /// `true` once the overall-operation deadline has been crossed; forces the
    /// next transient failure to terminate instead of scheduling another retry.
    let deadlineReached: Bool
    let terminalFailurePolicy: APIClientTerminalTransportFailurePolicy
}

struct APIClientSuccessfulHTTPAttempt {
    let data: Data
    let response: HTTPURLResponse
    let request: URLRequest
    let observation: APIClientObservationAttempt
}

struct APIClientEmptyResponseBodyError: Error {}

enum APIClientRetryPreparation {
    /// A token-bound refresh for the token the rejected request carried
    /// (`nil` when it carried none: an unbound refresh).
    case refreshToken(replacing: String?)
    case stepUp
    case backoff(Int)
    /// A server-provided wait, already clamped to `RetryAfterPolicy.ceiling`.
    case wait(Duration)
}

/// What a failed HTTP attempt said, for the recovery decisions that need more
/// than the mapped `AppError` (the envelope code, the `Retry-After` header).
struct APIClientRecoverableFailure {
    let error: AppError
    let data: Data
    let response: HTTPURLResponse
}

struct APIClientFailedHTTPAttempt {
    let request: URLRequest
    let number: Int
    let elapsed: Duration
    let statusCode: Int
    let requestId: String?
    let observationContext: APIObservationContext
}

extension APIClient {
    /// Erases an injected `Clock` into a sleeper plus a monotonic elapsed
    /// source. Opening the existential here lets the closures capture the
    /// concrete `Instant`, so elapsed measurement and sleeping share one
    /// timeline without exposing the clock as a generic parameter (the actor
    /// stays non-generic for its call sites in AppFeature).
    static func timeSources(
        from clock: some Clock<Duration>
    ) -> (@Sendable (Duration) async throws -> Void, @Sendable () -> Duration) {
        let origin = clock.now
        let sleepFor: @Sendable (Duration) async throws -> Void = { duration in
            try await clock.sleep(for: duration)
        }
        let elapsedNow: @Sendable () -> Duration = {
            origin.duration(to: clock.now)
        }
        return (sleepFor, elapsedNow)
    }

    /// Whether the injected clock has advanced past the endpoint's overall
    /// ceiling since the operation began. `false` when no ceiling is set.
    func overallDeadlineReached(
        policy: EndpointReliabilityPolicy,
        since operationStart: Duration
    ) -> Bool {
        guard let deadline = policy.overallDeadline else { return false }
        return elapsedNow() - operationStart >= deadline
    }

    static func retryAfter(from response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else {
            return nil
        }
        guard let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)),
              seconds.isFinite,
              seconds >= 0 else {
            return nil
        }
        return seconds
    }

    /// THROTTLE (CR1-contract-decode-exhaustive-15, Invariant 19): a GET that
    /// meets a 503 `throttled` retries after its `Retry-After`, clamped to
    /// `RetryAfterPolicy.ceiling` (CLAMP, Invariant 20), within the same retry
    /// count and overall deadline as the verifier backoff; without a usable
    /// header it backs off exponentially. A write is never replayed: the
    /// throttle may have struck after the write applied, so its wait travels
    /// with the failure to whoever retries it (`ServiceBusyRetryAfter`, read by
    /// `withAsyncRetry` in the outbox). `nil` = no retry.
    func serviceBusyRetryState(
        after failure: APIClientRecoverableFailure,
        endpoint: Endpoint,
        failedAttempt: APIClientFailedHTTPAttempt,
        currentState: APIClientRetryState
    ) async throws -> APIClientRetryState? {
        guard failure.error.isServiceBusy, failure.response.statusCode == 503 else { return nil }
        ServiceBusyRetryAfter.record(retryAfterSeconds: Self.retryAfter(from: failure.response))
        guard endpoint.method == .get,
              !currentState.deadlineReached,
              currentState.backoffAttempt < maximumTransientRetryCount(
                  for: endpoint,
                  policy: endpoint.reliabilityPolicy
              ) else {
            return nil
        }
        var nextState = currentState
        nextState.backoffAttempt += 1
        let honoured = Self.retryAfter(from: failure.response)
            .flatMap(RetryAfterPolicy.honouredWait(forRetryAfter:))
        try await prepareRetry(
            honoured.map(APIClientRetryPreparation.wait) ?? .backoff(nextState.backoffAttempt),
            failedAttempt: failedAttempt
        )
        return nextState
    }

    static func serverDate(from response: HTTPURLResponse) -> Date? {
        guard let value = response.value(forHTTPHeaderField: "Date") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        formatter.timeZone = TimeZone(identifier: "GMT")
        return formatter.date(from: value)
    }

    static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut,
             .networkConnectionLost,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    func elapsedSince(_ started: Duration) -> Duration {
        elapsedNow() - started
    }

    func recordObservation(
        request: URLRequest,
        observation: APIClientObservationAttempt,
        outcome: APIRequestObservation.Outcome,
        statusCode: Int? = nil,
        requestId: String? = nil,
        retryDisposition: APIRequestObservation.RetryDisposition = .final
    ) {
        recordObservation(
            request: request,
            attempt: observation.number,
            elapsed: elapsedSince(observation.started),
            outcome: outcome,
            statusCode: statusCode,
            requestId: requestId,
            retryDisposition: retryDisposition,
            context: observation.context
        )
    }

    func recordObservation(
        request: URLRequest,
        attempt: Int,
        elapsed: Duration,
        outcome: APIRequestObservation.Outcome,
        statusCode: Int? = nil,
        requestId: String? = nil,
        retryDisposition: APIRequestObservation.RetryDisposition = .final,
        context: APIObservationContext
    ) {
        observer.record(
            APIRequestObservation(
                method: APIRequestObservation.Method(request.httpMethod),
                route: request.url?.path ?? APIRouteSanitizer.unknownRoute,
                attempt: attempt,
                elapsed: elapsed,
                outcome: outcome,
                statusCode: statusCode,
                requestId: requestId,
                retryDisposition: retryDisposition
            ),
            context: context
        )
    }

    func extractRequestId(from data: Data) -> String? {
        let envelope = try? JSONCoding.decoder.decode(APIErrorEnvelope.self, from: data)
        return envelope?.error.requestId
    }
}
