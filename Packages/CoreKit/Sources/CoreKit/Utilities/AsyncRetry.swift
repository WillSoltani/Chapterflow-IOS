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

/// Runs an async operation with exponential backoff, retrying transient failures.
///
/// The delay grows by `multiplier` each attempt. When the thrown error is an
/// `AppError.rateLimited(retryAfter:)` carrying a concrete wait, that server-
/// provided delay is honored instead of the computed backoff, clamped to
/// ``RetryAfterPolicy/ceiling``. `shouldRetry`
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
        do {
            return try await operation()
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
