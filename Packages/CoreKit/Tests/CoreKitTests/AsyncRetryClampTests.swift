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

@Suite("Retry-After clamp")
struct AsyncRetryClampTests {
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
