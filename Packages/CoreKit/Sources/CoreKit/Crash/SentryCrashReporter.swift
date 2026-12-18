import Foundation
import Sentry

/// The Sentry-backed ``CrashReporter``.
///
/// This type is `internal` — it is never exported from CoreKit. All external
/// code works through the ``CrashReporter`` protocol obtained via
/// ``CrashReporterFactory/make(dsn:environment:)``. No symbol from the Sentry
/// SDK is visible outside this file.
/// concurrency-invariant: holds no mutable stored state; every method forwards
/// to `SentrySDK`, whose API is documented thread-safe. Nothing to synchronize.
final class SentryCrashReporter: CrashReporter, @unchecked Sendable {

    init(dsn: String, environment: String) {
        SentrySDK.start { options in
            options.dsn = dsn
            options.environment = environment
            options.enableCrashHandler = true
            options.attachStacktrace = true
            // Never forward PII to Sentry servers automatically.
            options.sendDefaultPii = false
            // Re-run the redaction pass before the event leaves, over exactly
            // the fields `cleanEvent` lists: message, exceptions, tags,
            // contexts, request, user, breadcrumbs and extras.
            options.beforeSend = { event in
                SentryCrashReporter.cleanEvent(event)
                return event
            }
        }
    }

    func addBreadcrumb(_ crumb: CrashBreadcrumb) {
        // CrashBreadcrumb.init already ran PIIScrubber at construction time.
        let b = Breadcrumb(level: crumb.level.sentryLevel, category: crumb.category)
        b.type = "default"
        b.message = crumb.message
        b.data = crumb.metadata
        SentrySDK.addBreadcrumb(b)
    }

    func captureError(_ error: any Error, context: [String: String]) {
        let scrubbed = PIIScrubber.scrub(context)
        SentrySDK.capture(error: error) { scope in
            for (key, value) in scrubbed {
                scope.setExtra(value: value, key: key)
            }
        }
    }

    func captureMessage(_ message: String, level: CrashBreadcrumb.Level) {
        let scrubbed = PIIScrubber.scrub(message)
        SentrySDK.capture(message: scrubbed) { scope in
            scope.setLevel(level.sentryLevel)
        }
    }

    // MARK: - beforeSend scrub (CL-143)

    /// Runs the redaction pass (``PIIScrubber``, `Logging/DiagnosticRedaction.swift`)
    /// over these event fields, and only these, before the event leaves:
    /// - each breadcrumb's `message` and string `data` values, and string `extra` values;
    /// - `message`: formatted, raw (`message`) and `params`;
    /// - each of `exceptions`: `type` and `value`;
    /// - `tags` values;
    /// - every string leaf of `context`, through nested dictionaries and arrays;
    /// - `request`: `url`, `queryString` and header values;
    /// - `user`: `email`, `username`, `name` and `ipAddress`.
    /// It adds nothing to the event: no account identifier is attached (OD-15).
    /// Internal rather than private only so `SentryEventScrubTests` can drive it.
    static func cleanEvent(_ event: Event) {
        scrubBreadcrumbsAndExtra(event)
        if let message = event.message {
            let scrubbed = SentryMessage(formatted: PIIScrubber.scrub(message.formatted))
            scrubbed.message = message.message.map { PIIScrubber.scrub($0) }
            scrubbed.params = message.params?.map { PIIScrubber.scrub($0) }
            event.message = scrubbed
        }
        for exception in event.exceptions ?? [] {
            exception.type = PIIScrubber.scrub(exception.type)
            exception.value = PIIScrubber.scrub(exception.value)
        }
        if let tags = event.tags {
            event.tags = PIIScrubber.scrub(tags)
        }
        if let context = event.context {
            event.context = context.mapValues { section in section.mapValues(scrubLeaves) }
        }
        if let request = event.request {
            request.url = request.url.map { PIIScrubber.scrub($0) }
            request.queryString = request.queryString.map { PIIScrubber.scrub($0) }
            request.headers = request.headers.map { PIIScrubber.scrub($0) }
        }
        if let user = event.user {
            user.email = user.email.map { PIIScrubber.scrub($0) }
            user.username = user.username.map { PIIScrubber.scrub($0) }
            user.name = user.name.map { PIIScrubber.scrub($0) }
            user.ipAddress = user.ipAddress.map { PIIScrubber.scrub($0) }
        }
    }

    private static func scrubBreadcrumbsAndExtra(_ event: Event) {
        event.breadcrumbs = event.breadcrumbs?.map { crumb in
            if let msg = crumb.message { crumb.message = PIIScrubber.scrub(msg) }
            if let data = crumb.data {
                crumb.data = data.reduce(into: [String: Any]()) { result, pair in
                    if let str = pair.value as? String {
                        result[pair.key] = PIIScrubber.scrub(str)
                    } else {
                        result[pair.key] = pair.value
                    }
                }
            }
            return crumb
        }
        if let extras = event.extra {
            event.extra = extras.reduce(into: [String: Any]()) { result, pair in
                if let str = pair.value as? String {
                    result[pair.key] = PIIScrubber.scrub(str)
                } else {
                    result[pair.key] = pair.value
                }
            }
        }
    }

    /// A context value with every string leaf scrubbed; other leaves unchanged.
    private static func scrubLeaves(_ value: Any) -> Any {
        switch value {
        case let string as String:
            return PIIScrubber.scrub(string)
        case let dictionary as [String: Any]:
            return dictionary.mapValues(scrubLeaves)
        case let array as [Any]:
            return array.map(scrubLeaves)
        default:
            return value
        }
    }
}

private extension CrashBreadcrumb.Level {
    var sentryLevel: SentryLevel {
        switch self {
        case .debug:    return .debug
        case .info:     return .info
        case .warning:  return .warning
        case .error:    return .error
        case .critical: return .fatal
        }
    }
}
