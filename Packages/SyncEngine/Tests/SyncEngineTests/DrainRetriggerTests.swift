import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// CL-077 (invariant 6): after a pass that leaves drainable rows through a
// retryable failure the engine starts another pass by itself, after a bounded,
// growing wait on the injected clock. Nothing else starts one.

/// Fails its first `failures` sends with `error`, then accepts. Records the
/// clock's time of every send, so the wait between passes is measured, not read
/// from a constant.
private actor ScriptedClient: APIClientProtocol {
    private let clock: BudgetManualClock
    private let error: AppError
    private var failuresLeft: Int
    private(set) var sendTimes: [Duration] = []

    init(clock: BudgetManualClock, failures: Int, error: AppError) {
        self.clock = clock
        failuresLeft = failures
        self.error = error
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        sendTimes.append(clock.now.offset)
        if failuresLeft > 0 {
            failuresLeft -= 1
            throw error
        }
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }

    func addFailures(_ count: Int) { failuresLeft += count }

    var callCount: Int { sendTimes.count }
}

private let server503 = AppError.server(code: "server_error", message: "Internal error.", requestId: "req-503")

/// Samples the clock or journal until the asserted state is observable (up to 10 s).
/// Neither exposes an async notification for arming a sleeper or changing a row.
private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

@MainActor
private func seedRow(_ context: ModelContext, id: String = "row", book: String = "book-1") throws {
    insertBudgetCursor(id: id, bookID: book, createdAt: Date(timeIntervalSince1970: 1_000), in: context)
    try context.save()
}

/// The row's status as a fresh reader sees it; `nil` once it is gone.
@MainActor
private func rowStatus(_ id: String, in container: ModelContainer) -> MutationStatus? {
    fetchBudgetRow(id, from: ModelContext(container))?.status
}

/// The wait the engine armed: the one sleeper left once a pass is over.
private func armedDelay(_ clock: BudgetManualClock) -> Duration? {
    guard clock.sleeperCount == 1, let wake = clock.earliestDeadline else { return nil }
    return wake.offset - clock.now.offset
}

@Suite("Drain re-trigger", .serialized, .timeLimit(.minutes(2)))
struct DrainRetriggerTests {

    @Test("a failed pass re-triggers by itself, each wait longer than the last and within the cap, until the row drains")
    @MainActor
    func failedPassRetriggersWithGrowingBoundedDelay() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        // Three in-pass attempts per pass; four failing passes, then the server accepts.
        let client = ScriptedClient(clock: clock, failures: 12, error: server503)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock, maxAdvances: 200) {
            await engine.triggerDrain(userId: "account-a")
            _ = await eventually { await rowStatus("row", in: container) == nil }
        }

        #expect(fetchBudgetRow("row", from: context) == nil, "drained with no external trigger")
        let times = await client.sendTimes
        #expect(times.count == 13)
        // The gap between a pass's last attempt and the next pass's first.
        let waits = stride(from: 3, to: times.count, by: 3).map { times[$0] - times[$0 - 1] }
        #expect(waits == [.seconds(30), .seconds(60), .seconds(120), .seconds(240)])
        await engine.waitForCurrentDrain()
        #expect(engine.status.phase == .idle)
    }

    @Test("the schedule starts within 30 s, doubles, and is capped within 15 min")
    func scheduleIsBounded() {
        let delays = (1...12).map { SyncEngine.retriggerDelay(afterFailedPass: $0) }
        #expect(delays.first == SyncEngine.retriggerFirstDelay)
        #expect(SyncEngine.retriggerFirstDelay <= .seconds(30))
        #expect(SyncEngine.retriggerDelayCap <= .seconds(15 * 60))
        #expect(delays.allSatisfy { $0 <= SyncEngine.retriggerDelayCap })
        #expect(delays.last == SyncEngine.retriggerDelayCap)
        for (earlier, later) in zip(delays, delays.dropFirst()) {
            #expect(later >= earlier)
            #expect(later > earlier || later == SyncEngine.retriggerDelayCap)
        }
        #expect(SyncEngine.retriggerDelay(afterFailedPass: 5_000) == SyncEngine.retriggerDelayCap, "no overflow")
    }

    @Test("stop() cancels and joins a pending re-trigger: no pass runs afterwards")
    @MainActor
    func stopCancelsPendingRetrigger() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 1, error: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await engine.drainAndWait(userId: "account-a")
        #expect(await eventually { armedDelay(clock) == SyncEngine.retriggerFirstDelay })

        await engine.stop()

        #expect(clock.sleeperCount == 0, "stop() joined the cancelled wait")
        clock.advance(to: BudgetInstant(offset: .seconds(3_600)))
        // No future retry should fire after stop; the engine has no signal for a wait it should never arm.
        try await Task.sleep(for: .milliseconds(50))
        #expect(await client.callCount == 1)
        #expect(fetchBudgetRow("row", from: context)?.status == .failed)
    }

    @Test("an auth pause never re-triggers")
    @MainActor
    func authPauseNeverRetriggers() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 5, error: .unauthenticated)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await engine.drainAndWait(userId: "account-a")
        // A paused pass must not arm another sleep; the clock has no signal for an absent sleeper.
        try await Task.sleep(for: .milliseconds(50))

        #expect(clock.sleeperCount == 0)
        #expect(engine.status.phase == .error)
        #expect(await client.callCount == 1)
    }

    @Test("a local-auth pause never re-triggers either")
    @MainActor
    func localAuthPauseNeverRetriggers() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 5, error: .localAuthUnavailable)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await engine.drainAndWait(userId: "account-a")
        // Local auth pause must leave the clock without a sleeper; the clock has no absence signal.
        try await Task.sleep(for: .milliseconds(50))

        #expect(clock.sleeperCount == 0)
    }

    @Test("a pass with nothing drainable left arms nothing: quarantined rows are not retried")
    @MainActor
    func nothingDrainableArmsNothing() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(
            id: "held", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        ).kindRaw = "someFutureKind"
        try context.save()
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 0, error: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await engine.drainAndWait(userId: "account-a")
        // A quarantined row must not arm another sleep; the clock has no signal for an absent sleeper.
        try await Task.sleep(for: .milliseconds(50))

        #expect(clock.sleeperCount == 0)
        #expect(engine.status.quarantinedCount == 1)
    }

    @Test("with no network path no wait is armed, and the path's return starts the pass")
    @MainActor
    func noPathArmsNothingAndItsReturnDrains() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 1, error: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)
        let lifecycle = await engine.lifecycleID

        await engine.networkPathChanged(isSatisfied: false, userId: "account-a", lifecycleID: lifecycle)
        await engine.drainAndWait(userId: "account-a")
        // An offline pass must not arm another sleep; the clock has no signal for an absent sleeper.
        try await Task.sleep(for: .milliseconds(50))
        #expect(clock.sleeperCount == 0, "a pass with no route would only spend attempts")

        await engine.networkPathChanged(isSatisfied: true, userId: "account-a", lifecycleID: lifecycle)
        await engine.waitForCurrentDrain()

        #expect(fetchBudgetRow("row", from: context) == nil)
        #expect(await client.callCount == 2)
    }

    @Test("losing the path cancels the armed wait")
    @MainActor
    func losingThePathCancelsTheWait() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 1, error: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)
        await engine.drainAndWait(userId: "account-a")
        #expect(await eventually { armedDelay(clock) != nil })
        let lifecycle = await engine.lifecycleID

        await engine.networkPathChanged(isSatisfied: false, userId: "account-a", lifecycleID: lifecycle)

        #expect(await eventually { clock.sleeperCount == 0 })
        #expect(await client.callCount == 1)
    }

    @Test("a pass that empties the outbox resets the schedule")
    @MainActor
    func emptiedOutboxResetsTheSchedule() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 2, error: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        // Two failures take the schedule to its second step.
        await engine.drainAndWait(userId: "account-a")
        #expect(await eventually { armedDelay(clock) == .seconds(30) })
        await engine.drainAndWait(userId: "account-a")
        #expect(await eventually { armedDelay(clock) == .seconds(60) })

        // An emptying pass, then a new failure: back to the first step.
        await engine.drainAndWait(userId: "account-a")
        #expect(fetchBudgetRow("row", from: context) == nil)
        #expect(await eventually { clock.sleeperCount == 0 }, "nothing left to retry")

        try seedRow(context, id: "next", book: "book-2")
        await client.addFailures(1)
        await engine.drainAndWait(userId: "account-a")
        #expect(await eventually { armedDelay(clock) == .seconds(30) })
    }

    @Test("a pass started by anyone else replaces the pending wait, so only one is ever armed")
    @MainActor
    func anExternalPassReplacesThePendingWait() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 1, error: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await engine.drainAndWait(userId: "account-a")
        #expect(await eventually { armedDelay(clock) != nil })

        await engine.drainAndWait(userId: "account-a")

        #expect(fetchBudgetRow("row", from: context) == nil)
        #expect(await eventually { clock.sleeperCount == 0 })
    }

    @Test("a re-trigger from an earlier lifecycle does nothing: a restart for another account cancels it")
    @MainActor
    func anotherLifecycleCancelsTheRetrigger() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 1, error: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await engine.drainAndWait(userId: "account-a")
        #expect(await eventually { armedDelay(clock) != nil })

        await engine.start(userId: "account-b")
        await engine.waitForCurrentDrain()
        #expect(clock.sleeperCount == 0)
        clock.advance(to: BudgetInstant(offset: .seconds(3_600)))
        // The old account must not retry after this advance; the engine has no signal for a suppressed retry.
        try await Task.sleep(for: .milliseconds(50))

        #expect(await client.callCount == 1, "account-a's row is not retried under account-b")
        #expect(fetchBudgetRow("row", from: context)?.status == .failed)
        await engine.stop()
    }

    @Test("a failed pass keeps re-triggering at the cap: only the ceiling or an applied row ends the wait")
    @MainActor
    func retriggerStopsWhenTheCeilingHoldsTheRow() async throws {
        let (container, context) = try makeBudgetContext()
        try seedRow(context)
        let clock = BudgetManualClock()
        let client = ScriptedClient(clock: clock, failures: 100, error: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock, maxAdvances: 200) {
            await engine.triggerDrain(userId: "account-a")
            _ = await eventually { await rowStatus("row", in: container) == .quarantined }
        }

        #expect(await client.callCount == SyncStore.defaultTerminalRetryCeiling)
        #expect(await eventually { clock.sleeperCount == 0 }, "nothing drainable, so nothing armed")
    }
}
