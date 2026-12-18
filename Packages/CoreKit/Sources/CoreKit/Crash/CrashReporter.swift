import Foundation

// MARK: - Breadcrumb

/// A breadcrumb attached to crash reports for trail-of-events context.
public struct CrashBreadcrumb: Sendable {
    public enum Level: String, Sendable {
        case debug, info, warning, error, critical
    }

    /// Logical category (e.g. `"network"`, `"navigation"`, `"auth"`).
    public let category: String
    /// Human-readable description — must never contain tokens or email addresses.
    public let message: String
    public let level: Level
    /// Structured metadata, scrubbed before reaching any external sink.
    public let metadata: [String: String]

    public init(
        category: String,
        message: String,
        level: Level = .info,
        metadata: [String: String] = [:]
    ) {
        self.category = category
        self.message = PIIScrubber.scrub(message)
        self.level = level
        self.metadata = PIIScrubber.scrub(metadata)
    }
}

// MARK: - Protocol

/// Vendor-swappable crash reporting and breadcrumb interface.
///
/// Nothing outside CoreKit imports the concrete vendor SDK (Sentry). Callers
/// depend only on this protocol; obtain an instance via
/// ``CrashReporterFactory/make(dsn:environment:)``.
///
/// Crash reports are NOT linked to the account (OD-15, CL-142): the interface
/// has no way to attach a user or account identifier, and the privacy
/// manifest declares crash, performance and other diagnostic data not linked.
public protocol CrashReporter: Sendable {
    /// Records a breadcrumb for the trail-of-events leading to a crash.
    func addBreadcrumb(_ breadcrumb: CrashBreadcrumb)
    /// Captures a non-fatal error for diagnostic review.
    func captureError(_ error: any Error, context: [String: String])
    /// Captures a non-fatal message.
    func captureMessage(_ message: String, level: CrashBreadcrumb.Level)
}

// MARK: - Noop

/// A no-op ``CrashReporter`` for empty DSN, tests, and previews.
public struct NoopCrashReporter: CrashReporter {
    public init() {}
    public func addBreadcrumb(_ breadcrumb: CrashBreadcrumb) {}
    public func captureError(_ error: any Error, context: [String: String]) {}
    public func captureMessage(_ message: String, level: CrashBreadcrumb.Level) {}
}

// MARK: - Factory

/// Creates the appropriate ``CrashReporter`` for the given DSN.
///
/// An empty `dsn` string produces a ``NoopCrashReporter`` with zero overhead.
/// All Sentry symbols remain confined to CoreKit internals.
public enum CrashReporterFactory {
    /// - Parameters:
    ///   - dsn: Sentry project DSN. Pass an empty string to fully disable.
    ///   - environment: Sentry environment tag (e.g. `"production"`, `"staging"`).
    public static func make(dsn: String, environment: String = "production") -> any CrashReporter {
        guard !dsn.isEmpty else { return NoopCrashReporter() }
        return SentryCrashReporter(dsn: dsn, environment: environment)
    }
}

// MARK: - PII Scrubbing

// The redaction pass itself lives in `Logging/DiagnosticRedaction.swift`, which
// also exports the `PIIScrubber` name this file's callers use. There is exactly
// one implementation so a breadcrumb, a crash attachment and a forced-`.public`
// log line cannot drift apart on what they consider safe to disclose.
