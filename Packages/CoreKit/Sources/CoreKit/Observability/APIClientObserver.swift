import Foundation
import os

/// Opaque, ephemeral context captured when an API operation begins.
///
/// The value can contain only session-generation tokens supplied by observers.
/// It never contains an account identifier or request data. `APIClient` carries
/// it back to the same observer when an attempt completes so a bounded recorder
/// can reject work that crossed a session transition.
public struct APIObservationContext: Sendable {
    let sessionGeneration: UInt64?
    let childContexts: [APIObservationContext]?

    /// An unscoped context used by observers that need no request-start state.
    public init() {
        sessionGeneration = nil
        childContexts = nil
    }

    init(sessionGeneration: UInt64) {
        self.sessionGeneration = sessionGeneration
        childContexts = nil
    }

    init(childContexts: [APIObservationContext]) {
        sessionGeneration = nil
        self.childContexts = childContexts
    }
}

/// A synchronous, nonthrowing hook called once for every actual API attempt.
///
/// The only input is a closed, privacy-safe value. Implementations must remain
/// bounded and must not perform JSON encoding, disk or network I/O, or create
/// unbounded tasks. Observation is never allowed to change request behavior.
public protocol APIClientObserver: Sendable {
    /// Captures any ephemeral observer state before an API operation begins.
    func captureContext() -> APIObservationContext

    func record(_ event: APIRequestObservation)

    /// Records against the context captured at request start.
    func record(_ event: APIRequestObservation, context: APIObservationContext)
}

public extension APIClientObserver {
    func captureContext() -> APIObservationContext {
        APIObservationContext()
    }

    func record(_ event: APIRequestObservation, context: APIObservationContext) {
        record(event)
    }
}

/// Bridges typed API observations into privacy-safe crash breadcrumbs, under an
/// explicit emission bound.
///
/// **Why the bound exists (WP-OBS-02).** This is the one observability path that
/// leaves the device without asking: a breadcrumb is retained by the crash SDK
/// and uploaded with the next report. `APIClient` calls it once per network
/// attempt, so a retry storm, a poll loop, or a paginating repository that never
/// terminates emits one breadcrumb per attempt with nothing in between. At base
/// 10,000 attempts produced 10,000 breadcrumbs. Cost — memory in the SDK's
/// buffer, bytes on the wire, and the reader's ability to find the signal — must
/// not scale with the failure.
///
/// The budget is spendable in full, then closed for the rest of the window. When
/// it closes, exactly one suppression breadcrumb is emitted, because a gap the
/// reader cannot see is a lie by omission: the trail must say that it stopped.
public final class CrashBreadcrumbAPIObserver: APIClientObserver, Sendable {

    /// Breadcrumbs admitted per ``budgetWindow``. Sized above any legitimate
    /// burst (a cold launch fans out well under a hundred requests) and far
    /// below a runaway loop, so the bound only ever bites on the pathology.
    public static let maxBreadcrumbsPerWindow = 120

    /// The rolling window the budget refills over.
    public static let budgetWindow: Duration = .seconds(60)

    private struct Budget {
        var windowStart: ContinuousClock.Instant
        var spent = 0
        var suppressionAnnounced = false
    }

    private enum Admission {
        case admit
        case announceSuppression
        case drop
    }

    private let reporter: any CrashReporter
    private let now: @Sendable () -> ContinuousClock.Instant
    private let budget: OSAllocatedUnfairLock<Budget>

    /// - Parameters:
    ///   - reporter: The crash sink breadcrumbs are handed to.
    ///   - now: Monotonic clock seam. Injected so the window boundary is proved
    ///     deterministically instead of by sleeping.
    public init(
        reporter: any CrashReporter,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.reporter = reporter
        self.now = now
        self.budget = OSAllocatedUnfairLock(initialState: Budget(windowStart: now()))
    }

    public func record(_ event: APIRequestObservation) {
        switch admit() {
        case .drop:
            return
        case .announceSuppression:
            reporter.addBreadcrumb(CrashBreadcrumb(
                category: "network",
                message: "api breadcrumb budget exhausted",
                level: .warning,
                metadata: [
                    "outcome": "suppressed",
                    "budget": String(Self.maxBreadcrumbsPerWindow),
                    "window": Self.windowLabel
                ]
            ))
        case .admit:
            var metadata: [String: String] = [
                "attempt": String(event.attempt),
                "duration": Self.durationBucket(event.elapsed),
                "method": event.method.rawValue,
                "outcome": event.outcome.rawValue,
                "retry": event.retryDisposition.rawValue,
                "route": event.route,
            ]
            if let statusCode = event.statusCode {
                metadata["status"] = String(statusCode)
            }
            if let requestId = event.requestId {
                metadata["requestId"] = requestId
            }

            reporter.addBreadcrumb(CrashBreadcrumb(
                category: "network",
                message: "\(event.method.rawValue) \(event.route) \(event.outcome.rawValue)",
                level: Self.level(for: event),
                metadata: metadata
            ))
        }
    }

    /// Decides one emission and charges the budget atomically, so two concurrent
    /// attempts cannot both read the last remaining token.
    private func admit() -> Admission {
        let instant = now()
        return budget.withLock { budget in
            if instant - budget.windowStart >= Self.budgetWindow {
                budget = Budget(windowStart: instant)
            }
            guard budget.spent >= Self.maxBreadcrumbsPerWindow else {
                budget.spent += 1
                return .admit
            }
            guard !budget.suppressionAnnounced else { return .drop }
            budget.suppressionAnnounced = true
            return .announceSuppression
        }
    }

    /// Whole seconds in the window, as a closed metadata value.
    private static let windowLabel: String = {
        "\(budgetWindow.components.seconds)s"
    }()

    private static func level(for event: APIRequestObservation) -> CrashBreadcrumb.Level {
        switch event.outcome {
        case .success, .cancellation:
            .info
        case .httpFailure:
            if let statusCode = event.statusCode, statusCode >= 500 {
                .error
            } else {
                .warning
            }
        case .networkFailure, .decodingFailure:
            event.retryDisposition == .willRetry ? .warning : .error
        }
    }

    private static func durationBucket(_ elapsed: Duration) -> String {
        if elapsed < .milliseconds(100) {
            "under_100ms"
        } else if elapsed < .milliseconds(500) {
            "100ms_to_500ms"
        } else if elapsed < .seconds(1) {
            "500ms_to_1s"
        } else if elapsed < .seconds(3) {
            "1s_to_3s"
        } else if elapsed < .seconds(10) {
            "3s_to_10s"
        } else {
            "10s_or_more"
        }
    }
}

/// A no-op observer for previews and tests that explicitly disable observation.
public struct NoopAPIClientObserver: APIClientObserver {
    public init() {}
    public func record(_ event: APIRequestObservation) {}
}
