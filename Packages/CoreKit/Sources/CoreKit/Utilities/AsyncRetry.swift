import Foundation

/// The one ceiling on any server-provided `Retry-After` the app honours (CLAMP,
/// CL-080, W4-SESSION-NETWORK Invariant 20).
///
/// A hostile or mistaken header (`Retry-After: 86400`) must never park a read or
/// the serialized outbox drain for a day. Both places that honour a server wait,
/// the `APIClient` GET retry and `withAsyncRetry`, clamp it here. Parsing stays
/// where it was: a malformed, negative, NaN or infinite header still parses to
/// `nil` (no hint at all).
public enum RetryAfterPolicy {
    /// C: the longest server-provided wait honoured anywhere, 60 seconds.
    public static let ceiling: Duration = .seconds(60)

    /// The wait to honour for a server hint of `seconds`: at most ``ceiling``;
    /// `nil` for a hint that is NaN, zero or negative (no usable hint).
    public static func honouredWait(forRetryAfter seconds: TimeInterval) -> Duration? {
        guard !seconds.isNaN, seconds > 0 else { return nil }
        guard seconds.isFinite else { return ceiling }
        return min(.seconds(seconds), ceiling)
    }
}

/// The server's `Retry-After` for a 503 `throttled` failure, carried beside the
/// error to whoever retries it (THROTTLE, CR1-contract-decode-exhaustive-15,
/// W4-SESSION-NETWORK Invariant 19: "the outbox honours it").
///
/// `AppError` has no slot for it: the throttled failure is an unrefused
/// `.server` value (retryable, never a refusal, since a write may have applied),
/// and giving `AppError` a new case or a fifth `.server` payload would change
/// every exhaustive switch and `.server` pattern across the feature packages.
/// So the client that parsed the header records the honoured wait for the task
/// that made the request, and ``withAsyncRetry(maxAttempts:initialDelay:multiplier:shouldRetry:clock:operation:)``
/// binds a fresh ``Sink`` around each attempt and waits what that attempt's
/// last service-busy response asked for. Outside a sink, recording is a no-op.
public enum ServiceBusyRetryAfter {
    /// Holds the honoured wait one attempt's service-busy response asked for.
    public final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var honoured: Duration?

        public init() {}

        /// The clamped wait, or `nil` when no usable `Retry-After` was recorded.
        public var wait: Duration? { lock.withLock { honoured } }

        fileprivate func store(_ wait: Duration?) {
            lock.withLock { honoured = wait }
        }
    }

    @TaskLocal public static var sink: Sink?

    /// Records the `Retry-After` (in seconds) of a 503 `throttled` response for
    /// the current task, clamped by ``RetryAfterPolicy``. A missing or unusable
    /// header records "no hint", replacing any earlier one.
    public static func record(retryAfterSeconds: TimeInterval?) {
        sink?.store(retryAfterSeconds.flatMap(RetryAfterPolicy.honouredWait(forRetryAfter:)))
    }

    /// Runs `operation` and returns its result together with the honoured wait
    /// its last service-busy response recorded.
    public static func capture<T>(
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

/// Runs an async operation with exponential backoff, retrying transient failures.
///
/// The delay grows by `multiplier` each attempt. When the thrown error is an
/// `AppError.rateLimited(retryAfter:)` carrying a concrete wait, that server-
/// provided delay is honored instead of the computed backoff, clamped to
/// ``RetryAfterPolicy/ceiling``. A 503 `throttled` failure (`isServiceBusy`)
/// waits the `Retry-After` its own attempt recorded through
/// ``ServiceBusyRetryAfter``, clamped the same way. `shouldRetry`
/// lets callers restrict which errors are worth retrying (defaults to
/// `AppError.isRetryable`, falling back to retrying unknown errors).
///
/// - Parameters:
///   - maxAttempts: Total attempts including the first (must be ≥ 1).
///   - initialDelay: Delay before the second attempt.
///   - multiplier: Backoff growth factor applied after each failure.
///   - shouldRetry: Predicate deciding whether a given error is retryable.
///   - clock: The clock every wait sleeps on. Defaults to `ContinuousClock`;
///     tests inject a fake clock so no real time passes.
///   - operation: The work to perform; retried on failure.
/// - Returns: The operation's successful value.
/// - Throws: The last error if all attempts fail (or the error is non-retryable).
public func withAsyncRetry<T: Sendable>(
    maxAttempts: Int = 3,
    initialDelay: Duration = .milliseconds(300),
    multiplier: Double = 2.0,
    shouldRetry: @Sendable (Error) -> Bool = { ($0 as? AppError)?.isRetryable ?? true },
    clock: any Clock<Duration> = ContinuousClock(),
    operation: @Sendable () async throws -> T
) async throws -> T {
    precondition(maxAttempts >= 1, "maxAttempts must be at least 1")
    var attempt = 1
    var delay = initialDelay

    while true {
        // A fresh sink per attempt: only the attempt that failed may name the wait.
        let serverHint = ServiceBusyRetryAfter.Sink()
        do {
            return try await ServiceBusyRetryAfter.$sink.withValue(serverHint) {
                try await operation()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard attempt < maxAttempts, shouldRetry(error) else {
                throw error
            }
            let wait: Duration
            if case AppError.rateLimited(let retryAfter?, _, _) = error,
               let honoured = RetryAfterPolicy.honouredWait(forRetryAfter: retryAfter) {
                wait = honoured
            } else if (error as? AppError)?.isServiceBusy == true, let honoured = serverHint.wait {
                wait = honoured
            } else {
                wait = delay
            }
            try await sleep(on: clock, for: wait)
            attempt += 1
            delay = delay * multiplier
        }
    }
}

/// Opens the injected clock so its own `Instant` type does the arithmetic.
private func sleep(on clock: some Clock<Duration>, for duration: Duration) async throws {
    try await clock.sleep(until: clock.now.advanced(by: duration), tolerance: nil)
}
