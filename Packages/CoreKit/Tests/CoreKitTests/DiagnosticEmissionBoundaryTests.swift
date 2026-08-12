import Testing
import Dispatch
import os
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

    // MARK: - No PII through the AppLog choke point itself

    /// `DiagnosticEmissionInventoryTests.appLogSurfaceIsRedacted` proves every
    /// `.public` interpolation inside `AppLog` NAMES `Self.publicMessage`. That is
    /// a claim about source text, and it stays green if `publicMessage` is itself
    /// reduced to a passthrough — which is precisely defect #1, the reason ~150
    /// call sites were publishing whatever they interpolated. The tests below call
    /// the transform and read what comes out, so the guarantee is behavioural:
    /// emptying `publicMessage`'s body fails a test instead of passing the suite.
    ///
    /// `AppLog.publicMessage` is the exact string every `.public` emission path
    /// hands to `os.Logger`, so asserting on its output asserts on what would be
    /// written to the unified log.

    @Test("the AppLog public-message transform removes a raw account identifier")
    func appLogPublicMessageRemovesAccountIdentifier() {
        let emitted = AppLog.publicMessage(
            "Notebook cache write failed for 'notebook.entries.\(Self.cognitoSubject)'"
        )
        #expect(!emitted.contains(Self.cognitoSubject),
                "AppLog would publish a raw account identifier: \(emitted)")
        #expect(emitted.contains("notebook.entries."),
                "AppLog destroyed the diagnosable part of the message: \(emitted)")
    }

    @Test("the AppLog public-message transform removes a credential and a search query")
    func appLogPublicMessageRemovesCredentialAndQuery() {
        let emitted = AppLog.publicMessage(
            "retry after 401: Authorization: Bearer abc.def.ghi for "
                + "https://api.example.test/book/search?q=how+do+i+stop+procrastinating"
        )
        #expect(!emitted.contains("abc.def.ghi"),
                "AppLog would publish a credential: \(emitted)")
        #expect(!emitted.contains("how+do+i+stop+procrastinating"),
                "AppLog would publish the user's search text: \(emitted)")
        #expect(emitted.contains("retry after 401"),
                "AppLog destroyed the diagnosable part of the message: \(emitted)")
    }

    @Test("the AppLog public-message transform bounds an unbounded line")
    func appLogPublicMessageIsBounded() {
        let emitted = AppLog.publicMessage(String(repeating: "x", count: 50_000))
        #expect(emitted.utf8.count <= DiagnosticRedaction.maxMessageBytes,
                "AppLog would publish an unbounded line: \(emitted.utf8.count) bytes")
    }

    // MARK: - No PII at the bound

    /// The shapes this repository really carries, each placed so the byte bound
    /// falls at every interior position of the value.
    struct IdentifierShape: Sendable, CustomStringConvertible {
        let name: String
        let secret: String
        var description: String { name }
    }

    private static let identifierShapes: [IdentifierShape] = [
        IdentifierShape(name: "cognito subject", secret: cognitoSubject),
        IdentifierShape(
            name: "bare JWT",
            secret: "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9"
                + ".eyJzdWIiOiI5ZjFjMmIzYSIsImV4cCI6MTc2NzIyNTYwMH0"
                + ".Q1dEc2FkZmFzZGZhc2RmYXNkZmFzZGZhc2RmYXNkZg"
        ),
        IdentifierShape(
            name: "APNs device token",
            secret: "740f4707bebcf74f9b7c25d48e3358945f6aa01da5ddb387462c7eaf61bb78ad"
        ),
        IdentifierShape(name: "email address", secret: "reader@example.test")
    ]

    /// The two guarantees interact, and their interaction is where a value gets
    /// out: bounding runs BEFORE the rules, so a cut landing inside an identifier
    /// leaves a fragment that matches no pattern and is then emitted verbatim and
    /// stamped `.public`. Nothing of the value may follow the key it was attached
    /// to; the key itself must survive, because the structure around the hole is
    /// the whole of the diagnosability this pass promises.
    @Test("an identifier straddling the byte bound cannot escape through the cut",
          arguments: identifierShapes)
    func redactsIdentifierStraddlingTheBound(shape: IdentifierShape) {
        let key = "account="
        let budget = DiagnosticRedaction.maxMessageBytes
            - DiagnosticRedaction.truncationMarker.utf8.count
        // A tail long enough that the message always exceeds the bound, whichever
        // interior position the cut is aimed at.
        let tail = " " + String(repeating: "z", count: 64)

        for cut in 1..<shape.secret.count {
            let head = String(repeating: "z", count: budget - cut - key.count)
            let result = DiagnosticRedaction.redact(head + key + shape.secret + tail)
            let escaped = key + String(shape.secret.prefix(1))

            #expect(!result.contains(escaped), """
                \(shape.name) escaped a bound landing \(cut) characters into it: \
                …\(result.suffix(72))
                """)
            #expect(result.contains(key),
                    "the structural key around the removed value was destroyed: …\(result.suffix(72))")
            #expect(result.utf8.count <= DiagnosticRedaction.maxMessageBytes,
                    "redacted message exceeded the declared bound: \(result.utf8.count)")
        }
    }

    // MARK: - Bounded cost (memory)

    @Test("an unbounded message is truncated to the declared byte bound")
    func boundsMessageLength() {
        let huge = String(repeating: "x", count: 200_000)
        let result = DiagnosticRedaction.redact(huge)
        #expect(result.utf8.count <= DiagnosticRedaction.maxMessageBytes,
                "redacted message exceeded the declared bound: \(result.utf8.count)")
    }

    // MARK: - Bounded cost (CPU)

    /// Defect #3 was an ORDERING defect, and the memory bound above cannot see
    /// it: `redact(_:)` re-bounds its result, so running the rules first and
    /// bounding afterwards still returns ≤ 1,024 bytes — the size assertion would
    /// pass, having first burned the entire quadratic cost. Measured on this
    /// machine with the pass's own email pattern over a run of `x`: 10,000 chars
    /// 1.3 s, 20,000 chars 5.3 s, 40,000 chars 29.8 s, 200,000 chars 632 s.
    ///
    /// So the assertion has to be on cost, and it has to FAIL rather than stall: a
    /// gate that hangs for ten minutes and then reports green is not a gate. The
    /// work runs off this task and the deadline is what is asserted, so a
    /// reordering is caught at the deadline instead of after it finishes.
    @Test("redaction bounds its input BEFORE any rule runs, so cost stays linear")
    func boundsRedactionCostBeforeRulesRun() async {
        // PII first, so the rules have real work to do either way; the run of `x`
        // is what the regressed ordering scans quadratically.
        let huge = "reader@example.test " + String(repeating: "x", count: 200_000)
        let budget = Duration.seconds(20)

        let finished = await Self.completes(within: budget) {
            _ = DiagnosticRedaction.redact(huge)
        }

        #expect(finished, """
            redact(_:) did not return within \(budget) for a 200,000-character message. \
            The length bound must be applied before any regular expression runs.
            """)
    }

    /// Runs `work` off the caller's task and waits at most `budget` for it,
    /// returning `false` at the deadline rather than waiting for the work.
    private static func completes(
        within budget: Duration,
        _ work: @escaping @Sendable () -> Void
    ) async -> Bool {
        let done = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.global(qos: .userInitiated).async {
            work()
            done.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now.advanced(by: budget)
        while ContinuousClock.now < deadline {
            if done.withLock({ $0 }) { return true }
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                break
            }
        }
        return done.withLock { $0 }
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
