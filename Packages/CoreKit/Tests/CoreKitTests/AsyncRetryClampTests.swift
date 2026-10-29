import Foundation
import Testing
@testable import CoreKit

// W4-SESSION-NETWORK red-team Q, CoreKit half (CLAMP, CL-080, Invariant 20):
// no honoured `Retry-After` waits longer than `RetryAfterPolicy.ceiling` (C).

/// A clock that never suspends: each sleep records how long it was asked to
/// wait and advances `now` by exactly that, so no real time passes.
private final class RecordingClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleeps: [Duration] = []

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    var recordedSleeps: [Duration] { lock.withLock { sleeps } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        lock.withLock {
            sleeps.append(current.duration(to: deadline))
            current = deadline
        }
    }
}

private actor FailThenSucceed {
    private var calls = 0
    private let error: AppError

    init(_ error: AppError) { self.error = error }

    func call() throws -> Int {
        calls += 1
        if calls == 1 { throw error }
        return calls
    }
}

/// Plays one scripted step per call: optionally records a 503 `throttled`
/// `Retry-After` the way `APIClient` does, then throws or succeeds.
private actor ScriptedAttempts {
    enum Step: Sendable {
        case fail(AppError, recordedRetryAfter: TimeInterval?)
        case succeed
    }

    private var steps: [Step]
    private(set) var calls = 0

    init(_ steps: [Step]) { self.steps = steps }

    func call() throws -> Int {
        calls += 1
        let step: Step = steps.isEmpty ? .succeed : steps.removeFirst()
        switch step {
        case .fail(let error, let retryAfter):
            if let retryAfter { ServiceBusyRetryAfter.record(retryAfterSeconds: retryAfter) }
            throw error
        case .succeed:
            return calls
        }
    }
}

/// The deployed 503 `throttled` (`_lib/http.ts:284-297`), as `ErrorMapper` maps it.
private let throttled = AppError.server(
    code: AppError.serviceBusyCode,
    message: "The service is temporarily busy. Please retry.",
    requestId: "req-503"
)

@Suite("Retry-After clamp")
struct AsyncRetryClampTests {
    @Test("a service-busy failure waits exactly the Retry-After its attempt recorded (1 s), not the backoff")
    func serviceBusyHonoursRecordedRetryAfter() async throws {
        let clock = RecordingClock()
        let source = ScriptedAttempts([.fail(throttled, recordedRetryAfter: 1)])

        let calls = try await withAsyncRetry(maxAttempts: 2, initialDelay: .milliseconds(300), clock: clock) {
            try await source.call()
        }

        #expect(calls == 2)
        #expect(clock.recordedSleeps == [.seconds(1)])
    }

    @Test("a service-busy Retry-After of 86400 waits exactly C")
    func serviceBusyRetryAfterIsClamped() async throws {
        let clock = RecordingClock()
        let source = ScriptedAttempts([.fail(throttled, recordedRetryAfter: 86_400)])

        _ = try await withAsyncRetry(maxAttempts: 2, initialDelay: .milliseconds(300), clock: clock) {
            try await source.call()
        }

        #expect(clock.recordedSleeps == [RetryAfterPolicy.ceiling])
    }

    @Test("only the failing attempt's own hint counts: a hint never leaks into a later attempt or another error")
    func serviceBusyHintIsPerAttempt() async throws {
        let clock = RecordingClock()
        let source = ScriptedAttempts([
            .fail(throttled, recordedRetryAfter: 1),
            .fail(throttled, recordedRetryAfter: nil),
            .fail(.offline, recordedRetryAfter: 5),
            .succeed,
        ])

        _ = try await withAsyncRetry(maxAttempts: 4, initialDelay: .milliseconds(300), clock: clock) {
            try await source.call()
        }

        // 1 s from attempt 1's header; attempt 2 recorded none (backoff 600 ms);
        // attempt 3 is not a service-busy failure (backoff 1.2 s).
        #expect(clock.recordedSleeps == [.seconds(1), .milliseconds(600), .milliseconds(1_200)])
    }

    @Test("recording outside a retry scope is a no-op, and capture returns what its operation recorded")
    func captureReturnsTheRecordedWait() async {
        ServiceBusyRetryAfter.record(retryAfterSeconds: 1)
        let (result, wait) = await ServiceBusyRetryAfter.capture { () throws -> Int in
            ServiceBusyRetryAfter.record(retryAfterSeconds: 2)
            throw throttled
        }
        #expect(wait == .seconds(2))
        #expect(throws: AppError.self) { try result.get() }

        let (_, none) = await ServiceBusyRetryAfter.capture { 1 }
        #expect(none == nil)
    }

    @Test("rateLimited with retryAfter 86400 sleeps exactly C on the injected clock")
    func hostileRetryAfterSleepsTheCeiling() async throws {
        let clock = RecordingClock()
        let source = FailThenSucceed(.rateLimited(retryAfter: 86_400))

        let calls = try await withAsyncRetry(maxAttempts: 2, initialDelay: .milliseconds(300), clock: clock) {
            try await source.call()
        }

        #expect(calls == 2)
        #expect(clock.recordedSleeps == [RetryAfterPolicy.ceiling])
        #expect(RetryAfterPolicy.ceiling == .seconds(60))
    }

    @Test("a Retry-After under the ceiling is honoured exactly")
    func shortRetryAfterIsHonoured() async throws {
        let clock = RecordingClock()
        let source = FailThenSucceed(.rateLimited(retryAfter: 2))

        _ = try await withAsyncRetry(maxAttempts: 2, initialDelay: .milliseconds(300), clock: clock) {
            try await source.call()
        }

        #expect(clock.recordedSleeps == [.seconds(2)])
    }

    @Test("no usable hint keeps the computed backoff on the injected clock")
    func noHintUsesBackoff() async throws {
        let clock = RecordingClock()
        let source = FailThenSucceed(.offline)

        _ = try await withAsyncRetry(maxAttempts: 2, initialDelay: .milliseconds(300), clock: clock) {
            try await source.call()
        }

        #expect(clock.recordedSleeps == [.milliseconds(300)])
    }

    static let clampCases: [(Double, Duration)] = [
        (86_400, .seconds(60)),
        (60, .seconds(60)),
        (59.5, .seconds(59.5)),
        (1, .seconds(1)),
        (.infinity, .seconds(60)),
    ]

    @Test("honouredWait clamps to C", arguments: clampCases)
    func honouredWaitClamps(seconds: Double, expected: Duration) {
        #expect(RetryAfterPolicy.honouredWait(forRetryAfter: seconds) == expected)
    }

    static let unusableHints: [Double] = [.nan, 0, -1, -.infinity]

    @Test("honouredWait is nil for NaN, zero and negative hints", arguments: unusableHints)
    func honouredWaitRejectsUnusableHints(seconds: Double) {
        #expect(RetryAfterPolicy.honouredWait(forRetryAfter: seconds) == nil)
    }
}

/// Test support (never in Sources, Invariant 24): runs `operation` inside a
/// fresh ``ServiceBusyRetryAfter/Sink``, as `withAsyncRetry` binds one per
/// attempt, and returns its result with the honoured wait it recorded.
extension ServiceBusyRetryAfter {
    static func capture<T>(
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
