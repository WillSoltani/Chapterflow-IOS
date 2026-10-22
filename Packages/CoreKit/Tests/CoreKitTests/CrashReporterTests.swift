import Testing
import Foundation
@testable import CoreKit

@Suite("PIIScrubber")
struct PIIScrubberTests {

    @Test("email addresses are replaced with [email]")
    func scrubsEmail() {
        let input = "User alice@example.com signed in"
        let result = PIIScrubber.scrub(input)
        #expect(!result.contains("alice@example.com"))
        #expect(result.contains("[email]"))
    }

    @Test("multiple emails in one string are all replaced")
    func scrubsMultipleEmails() {
        let input = "from: a@b.com to: c@d.org"
        let result = PIIScrubber.scrub(input)
        #expect(!result.contains("a@b.com"))
        #expect(!result.contains("c@d.org"))
        #expect(result.components(separatedBy: "[email]").count == 3) // two replacements
    }

    @Test("Bearer token is replaced with [token]")
    func scrubsBearerToken() {
        let input = "Authorization: Bearer eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.abc.def"
        let result = PIIScrubber.scrub(input)
        #expect(!result.contains("eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9"))
        #expect(result.contains("[token]"))
        #expect(result.contains("Bearer"))
    }

    @Test("bearer is case-insensitive")
    func scrubsBearerCaseInsensitive() {
        let input = "BEARER sometoken123"
        let result = PIIScrubber.scrub(input)
        #expect(!result.contains("sometoken123"))
        #expect(result.contains("[token]"))
    }

    @Test("plain text without PII is unchanged")
    func noOpOnSafeString() {
        let input = "GET /book/books/b1 → 200"
        #expect(PIIScrubber.scrub(input) == input)
    }

    @Test("dictionary values are all scrubbed")
    func scrubsDictionary() {
        let dict = [
            "path": "/books",
            "user": "alice@example.com",
            "token": "Bearer abc.def.ghi",
        ]
        let result = PIIScrubber.scrub(dict)
        #expect(result["user"] == "[email]")
        #expect(!result["token"]!.contains("abc.def.ghi"))
        #expect(result["path"] == "/books")
    }

    @Test("CrashBreadcrumb scrubs message at init time")
    func breadcrumbScrubsAtInit() {
        let crumb = CrashBreadcrumb(
            category: "auth",
            message: "token: Bearer eyJ.abc.def for user@test.com",
            level: .info
        )
        #expect(!crumb.message.contains("eyJ.abc.def"))
        #expect(!crumb.message.contains("user@test.com"))
    }

    @Test("CrashBreadcrumb scrubs metadata at init time")
    func breadcrumbScrubsMetadata() {
        let crumb = CrashBreadcrumb(
            category: "network",
            message: "GET /books → 200",
            level: .info,
            metadata: ["auth": "Bearer realtoken", "user": "alice@example.com"]
        )
        #expect(!crumb.metadata["auth"]!.contains("realtoken"))
        #expect(!crumb.metadata["user"]!.contains("alice@example.com"))
    }
}

@Suite("CrashReporterFactory")
struct CrashReporterFactoryTests {

    @Test("empty DSN produces NoopCrashReporter (compiles and runs silently)")
    func emptyDSNProducesNoop() {
        let reporter = CrashReporterFactory.make(dsn: "")
        // NoopCrashReporter: all calls are silent, nothing throws or crashes.
        reporter.addBreadcrumb(CrashBreadcrumb(category: "test", message: "hello"))
        reporter.captureError(AppError.offline, context: ["key": "value"])
        reporter.captureMessage("test message", level: .info)
    }

    @Test("NoopCrashReporter conforms to CrashReporter and does nothing")
    func noopCompiles() {
        let reporter: any CrashReporter = NoopCrashReporter()
        reporter.addBreadcrumb(CrashBreadcrumb(category: "nav", message: "pushed"))
        reporter.captureError(AppError.notFound, context: [:])
        reporter.captureMessage("noop", level: .debug)
    }
}

@Suite("CrashBreadcrumbAPIObserver")
struct CrashBreadcrumbAPIObserverTests {

    @Test("typed success observation adds only allowlisted breadcrumb fields")
    func successBreadcrumb() {
        var captured: CrashBreadcrumb?
        let spy = SpyCrashReporter { crumb in captured = crumb }
        let obs = CrashBreadcrumbAPIObserver(reporter: spy)

        obs.record(APIRequestObservation(
            method: .get,
            route: "/book/books/private-book-id",
            attempt: 2,
            elapsed: .milliseconds(720),
            outcome: .success,
            statusCode: 200,
            requestId: "req-observe1234567890",
            retryDisposition: .final
        ))

        let crumb = try! #require(captured)
        #expect(crumb.category == "network")
        #expect(crumb.level == .info)
        #expect(crumb.message == "GET /book/books/:id success")
        #expect(crumb.metadata == [
            "attempt": "2",
            "duration": "500ms_to_1s",
            "method": "GET",
            "outcome": "success",
            "requestId": "req-observe1234567890",
            "retry": "final",
            "route": "/book/books/:id",
            "status": "200",
        ])
        #expect(crumb.metadata["requestId"] == "req-observe1234567890")
        #expect(!crumb.message.contains("private-book-id"))
    }

    @Test("HTTP 5xx produces an error-level breadcrumb")
    func serverErrorLevel() {
        var captured: CrashBreadcrumb?
        let spy = SpyCrashReporter { crumb in captured = crumb }
        let obs = CrashBreadcrumbAPIObserver(reporter: spy)
        obs.record(APIRequestObservation(
            method: .post,
            route: "/book/me",
            attempt: 1,
            elapsed: .milliseconds(20),
            outcome: .httpFailure,
            statusCode: 500,
            requestId: nil,
            retryDisposition: .final
        ))
        #expect(captured?.level == .error)
    }

    @Test("cancellation is never an error-level breadcrumb")
    func cancellationLevel() {
        var captured: CrashBreadcrumb?
        let spy = SpyCrashReporter { crumb in captured = crumb }
        let obs = CrashBreadcrumbAPIObserver(reporter: spy)
        obs.record(APIRequestObservation(
            method: .get,
            route: "/book/me/export",
            attempt: 1,
            elapsed: .milliseconds(5),
            outcome: .cancellation,
            statusCode: nil,
            requestId: nil,
            retryDisposition: .final
        ))
        #expect(captured?.level == .info)
        #expect(captured?.category == "network")
        #expect(captured?.metadata["outcome"] == "cancellation")
    }

    @Test("breadcrumb reflection cannot contain URL, query, token, body, identifier, or raw error")
    func breadcrumbPrivacyBoundary() {
        var captured: CrashBreadcrumb?
        let spy = SpyCrashReporter { crumb in captured = crumb }
        let obs = CrashBreadcrumbAPIObserver(reporter: spy)
        let forbiddenValues = [
            "private-book-id",
            "private-query",
            "Bearer private-token",
            "private-body",
            "alice@example.com",
            "URLError",
            "timedOut",
        ]

        obs.record(APIRequestObservation(
            method: .get,
            route: "/book/books/private-book-id?query=private-query#Bearer%20private-token",
            attempt: 1,
            elapsed: .milliseconds(10),
            outcome: .networkFailure,
            statusCode: nil,
            requestId: "alice@example.com/private-body/URLError/timedOut",
            retryDisposition: .final
        ))

        let crumb = try! #require(captured)
        let reflected = String(reflecting: crumb)
        for value in forbiddenValues {
            #expect(!reflected.contains(value))
        }
        #expect(crumb.message == "GET /book/books/:id network_failure")
    }

    @Test("no-op observer accepts typed events without side effects")
    func noopObserver() {
        let observer: any APIClientObserver = NoopAPIClientObserver()
        observer.record(APIRequestObservation(
            method: .delete,
            route: "/book/me/notebook/private-entry",
            attempt: 1,
            elapsed: .zero,
            outcome: .success,
            statusCode: 204,
            requestId: nil,
            retryDisposition: .final
        ))
    }
}

// MARK: - MetricKitCrashSubscriber analytics wiring

#if os(iOS)
@Suite("MetricKitCrashSubscriber")
struct MetricKitCrashSubscriberTests {

    @Test("initialises with analytics and reporter without crashing")
    func initWithAnalytics() {
        let reporter = NoopCrashReporter()
        let analytics = SpyAnalyticsClient()
        let subscriber = MetricKitCrashSubscriber(reporter: reporter, analytics: analytics)
        // Just verify the object is created — `register()` requires a real device.
        #expect(subscriber != nil)
    }

    @Test("initialises with nil analytics (backward compatibility)")
    func initWithoutAnalytics() {
        let reporter = NoopCrashReporter()
        let subscriber = MetricKitCrashSubscriber(reporter: reporter)
        #expect(subscriber != nil)
    }
}
#endif

// MARK: - Spies

/// A test double that captures breadcrumbs added to a crash reporter.
private final class SpyCrashReporter: CrashReporter, @unchecked Sendable {
    private let onBreadcrumb: (CrashBreadcrumb) -> Void

    init(onBreadcrumb: @escaping (CrashBreadcrumb) -> Void) {
        self.onBreadcrumb = onBreadcrumb
    }

    func addBreadcrumb(_ breadcrumb: CrashBreadcrumb) { onBreadcrumb(breadcrumb) }
    func captureError(_ error: any Error, context: [String: String]) {}
    func captureMessage(_ message: String, level: CrashBreadcrumb.Level) {}
}

/// A test double that records tracked analytics events.
private final class SpyAnalyticsClient: AnalyticsClient, @unchecked Sendable {
    private(set) var tracked: [AnalyticsEvent] = []
    func track(_ event: AnalyticsEvent) { tracked.append(event) }
    func beacon(_ name: String, properties: [String: String]) {}
    func flush() async {}
}

// MARK: - Crash identity (CL-142)

/// CL-142 / OD-15: crash reports are NOT linked to the account. No production
/// source may attach an account identifier to the crash reporter, so the
/// privacy manifest can truthfully declare diagnostics not linked.
@Suite("Crash identity (CL-142)")
struct CrashIdentityTests {

    /// Every production `.swift` file under `Packages/*/Sources` and `ChapterFlow`.
    private static func productionSources(root: URL) -> [URL] {
        var files: [URL] = []
        let packages = root.appendingPathComponent("Packages")
        let packageDirs = (try? FileManager.default.contentsOfDirectory(
            at: packages, includingPropertiesForKeys: nil
        )) ?? []
        let bases = packageDirs.map { $0.appendingPathComponent("Sources") }
            + [root.appendingPathComponent("ChapterFlow")]
        for base in bases {
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else {
                continue
            }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let path = url.path
                if path.contains("/.build/") || path.contains("/checkouts/") { continue }
                files.append(url)
            }
        }
        return files
    }

    /// Patterns that attach an identity to a crash report: the protocol's old
    /// `setUser(id:)`, Sentry's `SentrySDK.setUser` / `scope.setUser`, and a
    /// `Sentry.User` / `User(userId:)` construction.
    private static let identityPatterns = [
        #"\bsetUser\s*\("#,
        #"\bSentry\.User\b"#,
        #"\bUser\s*\(\s*userId\s*:"#
    ]

    @Test("no production source attaches an account to crash reports")
    func noProductionSourceAttachesAnAccountToCrashReports() throws {
        let root = try #require(PrivacyManifestAuditTests.repoRoot(), "repo root not found from #filePath")
        let files = Self.productionSources(root: root)
        // Refuse a vacuous scan: it must cover many files, including the Sentry sink itself.
        #expect(files.count > 200, "the production-source scan covered only \(files.count) files")
        let sentrySink = files.first { $0.lastPathComponent == "SentryCrashReporter.swift" }
        let sinkURL = try #require(sentrySink, "the scan did not reach SentryCrashReporter.swift")
        let sinkSource = try String(contentsOf: sinkURL, encoding: .utf8)
        #expect(sinkSource.contains("SentrySDK"), "the scan read the wrong crash sink")

        let regexes = try Self.identityPatterns.map { try NSRegularExpression(pattern: $0) }
        var hits: [String] = []
        for url in files {
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if regexes.contains(where: { $0.firstMatch(in: line, range: range) != nil }) {
                    hits.append("\(url.path.replacingOccurrences(of: root.path + "/", with: "")):\(index + 1)")
                }
            }
        }
        #expect(hits.isEmpty, "crash identity attached at \(hits)")
    }
}
