import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// W4-SESSION-NETWORK red-team R (CLAMP, CL-080, Invariant 21): one row's
// dispatch, every retry and wait included, ends at D
// (`SyncEngine.snapshotDispatchDeadline`, 120 s on the injected clock); the row
// is recorded retryable and the pass goes on to other streams.

/// book-1's dispatch consumes clock time far past D and then fails retryably
/// (so without D its three attempts would hold the pass for ~3000 s); every
/// other dispatch applies and records when, on the clock, it ran.
private actor SlowFirstStreamClient: APIClientProtocol {
    private let clock: BudgetManualClock
    private(set) var slowCalls = 0
    private(set) var otherDispatchTimes: [Duration] = []

    init(clock: BudgetManualClock) { self.clock = clock }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if endpoint.path.contains("book-1") {
            slowCalls += 1
            try await clock.sleep(until: clock.now.advanced(by: .seconds(1_000)), tolerance: nil)
            throw AppError.offline
        }
        otherDispatchTimes.append(clock.now.offset)
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
}

@Suite("Snapshot dispatch deadline", .serialized, .timeLimit(.minutes(1)))
struct SnapshotDeadlineTests {
    @Test("the first row's dispatch outlives D; the pass records it retryable at D and dispatches the independent second row in the same pass")
    @MainActor
    func deadlineFreesThePass() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "slow", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        insertBudgetCursor(id: "independent", bookID: "book-2", createdAt: Date(timeIntervalSince1970: 2_000), in: context)
        try context.save()
        let clock = BudgetManualClock()
        let client = SlowFirstStreamClient(clock: clock)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        #expect(SyncEngine.snapshotDispatchDeadline == .seconds(120))
        #expect(SyncEngine.snapshotDispatchDeadline > RetryAfterPolicy.ceiling)
        #expect(await client.otherDispatchTimes == [SyncEngine.snapshotDispatchDeadline])
        #expect(await client.slowCalls == 1)
        let slow = try #require(fetchBudgetRow("slow", from: context))
        #expect(slow.status == .failed)
        #expect(slow.lastError == MutationFailureCode.deadlineExceeded.rawValue)
        #expect(slow.attemptCount == 1)
        #expect(fetchBudgetRow("independent", from: context) == nil, "applied and removed")
    }

    @Test("a dispatch that finishes inside D is untouched by it")
    @MainActor
    func fastDispatchIgnoresTheDeadline() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "fast", bookID: "book-2", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        try context.save()
        let clock = BudgetManualClock()
        let client = SlowFirstStreamClient(clock: clock)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        #expect(await client.otherDispatchTimes == [.zero])
        #expect(fetchBudgetRow("fast", from: context) == nil)
        #expect(clock.sleeperCount == 0, "the deadline sleeper was cancelled with the race")
    }
}
