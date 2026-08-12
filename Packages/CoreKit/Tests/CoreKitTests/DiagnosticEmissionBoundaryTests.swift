import Testing
import Foundation
@testable import CoreKit

/// WP-OBS-02 — the app must be diagnosable in production without betraying the
/// user. Two obligations are proved here, both against the REAL emitter types:
///
/// 1. **No PII, ever.** Everything that leaves the device through a breadcrumb,
///    a crash attachment or a forced-`.public` log line passes
///    ``DiagnosticRedaction``. The identifier shapes this repository actually
///    produces — the raw Cognito subject used as `AccountContext.accountID`, a
///    bare JWT with no `Bearer` prefix, an APNs hex device token, a URL with a
///    query string — must not survive.
/// 2. **Bounded cost.** A hot loop must not be able to flood an off-device sink.
///    The breadcrumb path is bounded explicitly and the bound is asserted at its
///    edge, not merely near it.
@Suite("Diagnostic emission boundary")
struct DiagnosticEmissionBoundaryTests {

    // MARK: - No PII, ever

    /// The exact identifier the app really carries: `AccountContext.accountID`
    /// is the raw Cognito subject, and it is interpolated into durable cache
    /// keys (`notebook.entries.<sub>`) that failure paths log.
    private static let cognitoSubject = "9f1c2b3a-7d4e-4f60-8a91-0b2c3d4e5f60"

    @Test("a raw account identifier never survives redaction")
    func redactsAccountIdentifier() {
        let message = "Notebook cache write failed for 'notebook.entries.\(Self.cognitoSubject)'"
        let result = DiagnosticRedaction.redact(message)
        #expect(!result.contains(Self.cognitoSubject),
                "account identifier survived redaction: \(result)")
        #expect(result.contains("notebook.entries."),
                "redaction destroyed the diagnosable part of the message: \(result)")
    }

    @Test("a bare JWT with no Bearer prefix never survives redaction")
    func redactsBareJWT() {
        let jwt = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9"
            + ".eyJzdWIiOiI5ZjFjMmIzYSIsImV4cCI6MTc2NzIyNTYwMH0"
            + ".Q1dEc2FkZmFzZGZhc2RmYXNkZmFzZGZhc2RmYXNkZg"
        let result = DiagnosticRedaction.redact("token refresh failed: \(jwt)")
        #expect(!result.contains(jwt), "bare JWT survived redaction: \(result)")
    }

    @Test("an APNs hex device token never survives redaction")
    func redactsDeviceToken() {
        let token = "740f4707bebcf74f9b7c25d48e3358945f6aa01da5ddb387462c7eaf61bb78ad"
        let result = DiagnosticRedaction.redact("APNs registration: \(token)")
        #expect(!result.contains(token), "device token survived redaction: \(result)")
    }

    @Test("a URL query string never survives redaction")
    func redactsURLQuery() {
        let url = "https://api.example.test/book/books/b-42?q=how+do+i+stop+procrastinating&token=abc123"
        let result = DiagnosticRedaction.redact("request failed: \(url)")
        #expect(!result.contains("how+do+i+stop+procrastinating"),
                "search query survived redaction: \(result)")
        #expect(!result.contains("token=abc123"),
                "query credential survived redaction: \(result)")
    }

    @Test("an email address never survives redaction")
    func redactsEmail() {
        let result = DiagnosticRedaction.redact("signed in as reader@example.test")
        #expect(!result.contains("reader@example.test"))
    }

    @Test("a Bearer token never survives redaction")
    func redactsBearerToken() {
        let result = DiagnosticRedaction.redact("Authorization: Bearer abc.def.ghi")
        #expect(!result.contains("abc.def.ghi"))
        #expect(result.contains("Bearer"), "the diagnosable scheme label must remain")
    }

    @Test("a safe operational message is passed through unchanged")
    func safeMessageUnchanged() {
        let message = "GET /book/books/:id http_failure status=503 attempt=2"
        #expect(DiagnosticRedaction.redact(message) == message)
    }

    // MARK: - Bounded cost (memory)

    @Test("an unbounded message is truncated to the declared byte bound")
    func boundsMessageLength() {
        let huge = String(repeating: "x", count: 200_000)
        let result = DiagnosticRedaction.redact(huge)
        #expect(result.utf8.count <= DiagnosticRedaction.maxMessageBytes,
                "redacted message exceeded the declared bound: \(result.utf8.count)")
    }

    // MARK: - Bounded cost (off-device volume)

    /// A hot retry loop is the realistic flood: one observation per attempt with
    /// nothing between the emitter and the vendor sink.
    @Test("a hot loop cannot flood the off-device breadcrumb sink")
    func boundsBreadcrumbVolume() {
        let spy = CountingCrashReporter()
        let observer = CrashBreadcrumbAPIObserver(reporter: spy)

        for _ in 0..<10_000 {
            observer.record(Self.observation())
        }

        #expect(spy.breadcrumbCount <= CrashBreadcrumbAPIObserver.maxBreadcrumbsPerWindow + 1,
                "breadcrumb emission was unbounded: \(spy.breadcrumbCount) emitted")
    }

    @Test("the bound admits exactly the budget and refuses the next emission")
    func breadcrumbBoundIsExactAtItsEdge() {
        let budget = CrashBreadcrumbAPIObserver.maxBreadcrumbsPerWindow
        let spy = CountingCrashReporter()
        let observer = CrashBreadcrumbAPIObserver(reporter: spy)

        for _ in 0..<budget {
            observer.record(Self.observation())
        }
        #expect(spy.breadcrumbCount == budget,
                "the budget must be spendable in full, got \(spy.breadcrumbCount)")

        let suppressedIndex = spy.breadcrumbCount
        observer.record(Self.observation())
        let afterOverflow = spy.breadcrumbCount

        // Exceeding the budget must not emit another observation breadcrumb. One
        // single suppression notice is allowed so the gap is never silent — an
        // omitted signal the reader cannot see would be a lie by omission.
        #expect(afterOverflow <= budget + 1,
                "the emission past the budget was not suppressed: \(afterOverflow)")
        if afterOverflow == budget + 1 {
            #expect(spy.breadcrumb(at: suppressedIndex)?.category == "network")
            #expect(spy.breadcrumb(at: suppressedIndex)?.metadata["outcome"] == "suppressed")
        }

        for _ in 0..<50 {
            observer.record(Self.observation())
        }
        #expect(spy.breadcrumbCount == afterOverflow,
                "suppression notice repeated within one window: \(spy.breadcrumbCount)")
    }

    @Test("a fresh observer starts with a full budget")
    func budgetIsPerObserver() {
        let spy = CountingCrashReporter()
        let observer = CrashBreadcrumbAPIObserver(reporter: spy)
        observer.record(Self.observation())
        #expect(spy.breadcrumbCount == 1)
    }

    /// The bound must throttle a flood, not permanently blind the reader. Proved
    /// on an injected monotonic clock so no wall time passes and the boundary is
    /// exact rather than approximately observed.
    @Test("the budget refills on the next window and never blinds the trail forever")
    func budgetRefillsAtTheWindowBoundary() {
        let budget = CrashBreadcrumbAPIObserver.maxBreadcrumbsPerWindow
        let window = CrashBreadcrumbAPIObserver.budgetWindow
        let clock = MutableInstant()
        let spy = CountingCrashReporter()
        let observer = CrashBreadcrumbAPIObserver(reporter: spy) { clock.value }

        for _ in 0..<(budget + 40) {
            observer.record(Self.observation())
        }
        let afterFirstWindow = spy.breadcrumbCount
        #expect(afterFirstWindow == budget + 1,
                "expected a full budget plus one suppression notice, got \(afterFirstWindow)")

        // One tick short of the window: still closed.
        clock.value = clock.value.advanced(by: window - .milliseconds(1))
        observer.record(Self.observation())
        #expect(spy.breadcrumbCount == afterFirstWindow,
                "the budget refilled before the window elapsed")

        // At the boundary: the trail resumes.
        clock.value = clock.value.advanced(by: .milliseconds(1))
        observer.record(Self.observation())
        #expect(spy.breadcrumbCount == afterFirstWindow + 1,
                "the budget never refilled — the trail would stay blind for the process lifetime")
        #expect(spy.breadcrumb(at: afterFirstWindow)?.metadata["outcome"] == "network_failure")
    }

    // MARK: - Fixtures

    private static func observation() -> APIRequestObservation {
        APIRequestObservation(
            method: .get,
            route: "/book/books/b-42/chapters/3",
            attempt: 1,
            elapsed: .milliseconds(12),
            outcome: .networkFailure,
            statusCode: nil,
            requestId: nil,
            retryDisposition: .willRetry
        )
    }
}

// MARK: - Spy

/// A monotonic instant the test advances by hand.
/// concurrency-invariant: touched only from the synchronous test body.
private final class MutableInstant: @unchecked Sendable {
    var value = ContinuousClock.now
}

/// Counts every breadcrumb that reaches the vendor sink.
/// concurrency-invariant: touched only from the synchronous test body.
private final class CountingCrashReporter: CrashReporter, @unchecked Sendable {
    private var breadcrumbs: [CrashBreadcrumb] = []

    var breadcrumbCount: Int { breadcrumbs.count }
    func breadcrumb(at index: Int) -> CrashBreadcrumb? {
        breadcrumbs.indices.contains(index) ? breadcrumbs[index] : nil
    }

    func setUser(id: String?) {}
    func addBreadcrumb(_ breadcrumb: CrashBreadcrumb) { breadcrumbs.append(breadcrumb) }
    func captureError(_ error: any Error, context: [String: String]) {}
    func captureMessage(_ message: String, level: CrashBreadcrumb.Level) {}
}
