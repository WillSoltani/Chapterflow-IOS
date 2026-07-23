import Foundation

/// The bounded transport behavior an ``Endpoint`` permits.
///
/// Writes intentionally have no automatic replay, including after auth or
/// transient failures. A future package may add keyed-write retry only after
/// the backend defines and implements the complete idempotency contract; this
/// policy does not send an idempotency key.
public struct EndpointReliabilityPolicy: Sendable, Equatable {
    public enum RetryPolicy: Sendable, Equatable {
        case none
        case boundedTransientRead(maxRetries: Int)

        var maximumRetryCount: Int {
            switch self {
            case .none:
                return 0
            case let .boundedTransientRead(maxRetries):
                return max(0, maxRetries)
            }
        }
    }

    public enum SuccessStatusPolicy: Sendable, Equatable {
        case successfulResponses
        case exact(Set<Int>)

        func accepts(_ statusCode: Int) -> Bool {
            switch self {
            case .successfulResponses:
                return (200..<300).contains(statusCode)
            case let .exact(statusCodes):
                return statusCodes.contains(statusCode)
            }
        }
    }

    public enum EmptyBodyPolicy: Sendable, Equatable {
        case disallowed
        case allowed
    }

    public let timeout: TimeInterval
    public let retryPolicy: RetryPolicy
    public let successStatusPolicy: SuccessStatusPolicy
    public let emptyBodyPolicy: EmptyBodyPolicy
    /// A bounded ceiling on the *whole* operation, spanning every retry and
    /// backoff. Enforced against the client's injected `Clock`, so it fires
    /// deterministically under a fake clock in tests and against real
    /// monotonic time in production. `nil` means only the per-attempt
    /// ``timeout`` and the bounded retry count constrain the operation.
    ///
    /// The ceiling is checked between attempts (never mid-flight), so it caps
    /// the retry sequence rather than interrupting an in-progress transport
    /// attempt — that remains the per-attempt ``timeout``'s job.
    public let overallDeadline: Duration?

    public init(
        timeout: TimeInterval = 60,
        retryPolicy: RetryPolicy,
        successStatusPolicy: SuccessStatusPolicy = .successfulResponses,
        emptyBodyPolicy: EmptyBodyPolicy = .disallowed,
        overallDeadline: Duration? = .seconds(30)
    ) {
        self.timeout = timeout.isFinite && timeout > 0 ? timeout : 60
        self.retryPolicy = retryPolicy
        self.successStatusPolicy = successStatusPolicy
        self.emptyBodyPolicy = emptyBodyPolicy
        self.overallDeadline = overallDeadline.map { $0 > .zero ? $0 : .seconds(30) }
    }
}

public extension Endpoint {
    /// The resolved policy. Assigning an override is intentionally explicit;
    /// existing endpoint call sites continue using method-based defaults.
    var reliabilityPolicy: EndpointReliabilityPolicy {
        get {
            if let reliabilityPolicyOverride {
                return reliabilityPolicyOverride
            }
            switch method {
            case .get:
                return EndpointReliabilityPolicy(
                    retryPolicy: .boundedTransientRead(maxRetries: 3)
                )
            case .post, .patch, .put, .delete:
                return EndpointReliabilityPolicy(retryPolicy: .none)
            }
        }
        set {
            reliabilityPolicyOverride = newValue
        }
    }
}
