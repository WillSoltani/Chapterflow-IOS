import Foundation
import Persistence
import Testing
@testable import AuthKit

// Test support for W4-SESSION-NETWORK's deadline, offline and token-bound
// refresh suites (kept apart from SessionLifecycleTestSupport.swift, which sits
// near the 600-line lint limit).

// MARK: - Manual session clock (W4-SESSION-NETWORK deadlines)

/// A `Clock` that only moves when the test calls ``advance(by:)``, for the
/// restore and token-acquisition deadlines. A sleeper parks on a continuation
/// until the clock passes its deadline, and answers cancellation at once, so a
/// cancelled deadline timer never parks a run.
final class ManualSessionClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        let id: UUID
        let deadline: Instant
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [Sleeper] = []
    private var cancelledBeforeParking: Set<UUID> = []
    private var requested: [Duration] = []

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }

    /// Every duration a sleeper asked for, in arrival order.
    var requestedSleeps: [Duration] { lock.withLock { requested } }
    var pendingSleeperCount: Int { lock.withLock { sleepers.count } }

    func sleep(until deadline: Instant, tolerance _: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Outcome { case fire, cancel, park }
                let outcome: Outcome = lock.withLock {
                    requested.append(current.duration(to: deadline))
                    if cancelledBeforeParking.remove(id) != nil { return .cancel }
                    if deadline <= current { return .fire }
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    return .park
                }
                switch outcome {
                case .fire: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                case .park: break
                }
            }
        } onCancel: {
            let parked: CheckedContinuation<Void, Error>? = lock.withLock {
                if let index = sleepers.firstIndex(where: { $0.id == id }) {
                    return sleepers.remove(at: index).continuation
                }
                cancelledBeforeParking.insert(id)
                return nil
            }
            parked?.resume(throwing: CancellationError())
        }
    }

    /// Moves the clock forward and wakes every sleeper whose deadline it passed.
    func advance(by duration: Duration) {
        let due: [CheckedContinuation<Void, Error>] = lock.withLock {
            current = current.advanced(by: duration)
            let ready = sleepers.filter { $0.deadline <= current }
            sleepers.removeAll { $0.deadline <= current }
            return ready.map(\.continuation)
        }
        due.forEach { $0.resume() }
    }

    /// Suspends until `count` sleepers are parked, or gives up and records it.
    func waitForSleepers(_ count: Int) async {
        for _ in 0..<4_000 { // 20 s: a stalled main actor must not read as "never"
            if pendingSleeperCount >= count { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for \(count) parked sleeper(s); saw \(pendingSleeperCount)")
    }
}

/// Polls a main-actor condition with a bound, for state a background task
/// (a deadline timer, a released flight) moves.
@MainActor
func waitUntil(_ description: String, _ condition: @MainActor () -> Bool) async {
    for _ in 0..<400 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting until \(description)")
}

/// A token store that counts writes, so a test can prove a late refresh saved
/// its tokens exactly once.
final class CountingTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: StoredTokens?
    private var saves = 0

    init(tokens: StoredTokens?) { self.tokens = tokens }

    func save(_ tokens: StoredTokens) throws { lock.withLock { self.tokens = tokens; saves += 1 } }
    func load() throws -> StoredTokens? { lock.withLock { tokens } }
    func delete() throws { lock.withLock { tokens = nil } }

    var saveCount: Int { lock.withLock { saves } }
}

/// Awaits `task` for at most `timeout` of REAL time. On timeout it records the
/// failure and cancels the task, which releases a token waiter through
/// `SessionManager`'s cancellation handler, so a missing deadline fails the
/// test instead of parking the run (`.timeLimit` cannot interrupt an `await`
/// on an unstructured task).
func valueWithin<T: Sendable>(
    _ task: Task<T, Error>,
    timeout: Duration = .seconds(5),
    _ description: String = "the task"
) async -> Result<T, Error> {
    let fired = TimeoutFlag()
    let timer = Task {
        try? await Task.sleep(for: timeout)
        guard !Task.isCancelled else { return }
        fired.set()
        task.cancel()
    }
    let result = await task.result
    timer.cancel()
    if fired.isSet { Issue.record("Timed out after \(timeout) waiting for \(description)") }
    return result
}

final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// One test's session under test, its scripted Cognito client, its mirror and
/// (for deadline tests) its manual clock.
struct SessionHarness<Store: TokenStoring> {
    let session: SessionManager
    let client: ScriptedCognitoSessionClient
    let store: Store
    var clock = ManualSessionClock()
}
