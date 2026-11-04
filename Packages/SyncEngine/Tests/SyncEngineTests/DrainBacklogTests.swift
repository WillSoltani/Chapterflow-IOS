import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// CL-076 (invariants 1-4) and the W4 hand-off on `status.lastError`. One trigger
// drains the whole outbox, a page boundary changes nothing about causal order or
// fairness, and the status speaks only about drainable rows.

/// Accepts every dispatch except those whose path contains a failing fragment,
/// recording the order of dispatches. `onFirstDispatch` runs inside the first
/// send, so a test can write a row while a pass is under way.
private actor DrainStubClient: APIClientProtocol {
    private(set) var paths: [String] = []
    private let failingFragment: String?
    private let failure: AppError
    private var onFirstDispatch: (@Sendable () async throws -> Void)?

    init(
        failing fragment: String? = nil,
        with failure: AppError = .forbidden,
        onFirstDispatch: (@Sendable () async throws -> Void)? = nil
    ) {
        failingFragment = fragment
        self.failure = failure
        self.onFirstDispatch = onFirstDispatch
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        paths.append(endpoint.path)
        if let hook = onFirstDispatch {
            onFirstDispatch = nil
            try await hook()
        }
        if let failingFragment, endpoint.path.contains(failingFragment) { throw failure }
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }

    var callCount: Int { paths.count }
}

/// Holds its first dispatch until released, so a test can read the status of a
/// pass that is still running.
private actor HoldFirstClient: APIClientProtocol {
    private var gate: CheckedContinuation<Void, Never>?
    private var held = false
    private(set) var hasStarted = false

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if !held {
            held = true
            hasStarted = true
            await withCheckedContinuation { gate = $0 }
        }
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}

@MainActor
private func insertBacklog(
    count: Int,
    bookPrefix: String = "book",
    idPrefix: String = "row",
    startingAt start: TimeInterval = 1_000,
    in context: ModelContext
) {
    for index in 0..<count {
        insertBudgetCursor(
            id: "\(idPrefix)-\(index)",
            bookID: "\(bookPrefix)-\(index)",
            createdAt: Date(timeIntervalSince1970: start + TimeInterval(index)),
            in: context
        )
    }
}

@MainActor
private func allRows(_ context: ModelContext) throws -> [PendingMutation] {
    try context.fetch(FetchDescriptor<PendingMutation>())
}

@Suite("Drain backlog", .serialized, .timeLimit(.minutes(3)))
struct DrainBacklogTests {

    @Test("a backlog larger than one page drains on one trigger: 450 rows, an accepting server, 0 left, idle")
    @MainActor
    func backlogLargerThanOnePageDrainsInOneTrigger() async throws {
        let (container, context) = try makeBudgetContext()
        insertBacklog(count: 450, in: context)
        try context.save()
        let client = DrainStubClient()
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.triggerDrain(userId: "account-a")
        await engine.waitForCurrentDrain()

        #expect(try allRows(context).isEmpty, "every row was applied and removed")
        #expect(await client.callCount == 450)
        #expect(engine.status.phase == .idle)
        #expect(engine.status.pendingCount == 0)
        #expect(engine.status.lastSyncedDate != nil)
    }

    @Test("rows sharing one createdAt across a page boundary each dispatch exactly once")
    @MainActor
    func identicalTimestampsSurviveTheKeysetCursor() async throws {
        let (container, context) = try makeBudgetContext()
        let sameInstant = Date(timeIntervalSince1970: 5_000)
        for index in 0..<230 {
            // Mixed case and width: the page order and the cursor must agree.
            let id = index.isMultiple(of: 2) ? "Row-\(index)" : "row-\(index)"
            insertBudgetCursor(id: id, bookID: "book-\(index)", createdAt: sameInstant, in: context)
        }
        try context.save()
        let client = DrainStubClient()
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(try allRows(context).isEmpty)
        let paths = await client.paths
        #expect(paths.count == 230)
        #expect(Set(paths).count == 230, "no row dispatched twice")
    }

    @Test("an account whose only rows are quarantined is idle, with the rows counted apart from pending")
    @MainActor
    func quarantinedRowsNeverPinPhaseToError() async throws {
        let (container, context) = try makeBudgetContext()
        let held = insertBudgetCursor(
            id: "held", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        held.statusRaw = MutationStatus.quarantined.rawValue
        held.lastError = MutationQuarantineReason.malformedPayload.safeCode
        try context.save()
        let engine = SyncEngine(apiClient: DrainStubClient(), container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(engine.status.phase == .idle)
        #expect(engine.status.pendingCount == 0)
        #expect(engine.status.quarantinedCount == 1, "the empty-snapshot exit publishes the held count too")
        #expect(engine.status.lastError == nil)
    }

    @Test("a backlog still draining reads syncing, and pendingCount leaves the held rows out")
    @MainActor
    func backlogStillDrainingIsSyncing() async throws {
        let (container, context) = try makeBudgetContext()
        insertBacklog(count: 3, in: context)
        let held = insertBudgetCursor(
            id: "held", bookID: "book-held", createdAt: Date(timeIntervalSince1970: 900), in: context
        )
        held.statusRaw = MutationStatus.quarantined.rawValue
        held.lastError = MutationQuarantineReason.unknownKind.safeCode
        try context.save()
        let client = HoldFirstClient()
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.triggerDrain(userId: "account-a")
        for _ in 0..<2_000 where await !client.hasStarted {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await client.hasStarted)
        #expect(engine.status.phase == .syncing)
        #expect(engine.status.pendingCount == 3, "the quarantined row is not pending")

        await client.release()
        await engine.waitForCurrentDrain()
        #expect(engine.status.phase == .idle)
        #expect(engine.status.pendingCount == 0)
        #expect(engine.status.quarantinedCount == 1)
    }

    @Test("a stream blocked on the first page stays blocked on the second: causal order holds at the boundary")
    @MainActor
    func causalOrderHoldsAcrossThePageBoundary() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(
            id: "early", bookID: "blocked-book", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        insertBacklog(count: SyncStore.drainPageSize + 20, startingAt: 2_000, in: context)
        insertBudgetCursor(
            id: "late", bookID: "blocked-book", createdAt: Date(timeIntervalSince1970: 9_000), in: context
        )
        try context.save()
        let client = DrainStubClient(failing: "blocked-book")
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        let rows = try allRows(context)
        #expect(Set(rows.map(\.mutationId)) == ["early", "late"], "every independent row applied")
        let late = try #require(fetchBudgetRow("late", from: context))
        #expect(late.status == .pending, "the later row in the stream never went out")
        #expect(late.attemptCount == 0)
        #expect(await client.paths.filter { $0.contains("blocked-book") }.count == 1)
    }

    @Test("more than a page of failed rows at the head cannot starve later independent rows")
    @MainActor
    func failedHeadCannotStarveLaterRows() async throws {
        let (container, context) = try makeBudgetContext()
        let failedHead = SyncStore.drainPageSize + 40
        for index in 0..<failedHead {
            let row = insertBudgetCursor(
                id: "failed-\(index)",
                bookID: "refused-\(index)",
                createdAt: Date(timeIntervalSince1970: 1_000 + TimeInterval(index)),
                in: context
            )
            row.statusRaw = MutationStatus.failed.rawValue
            row.attemptCount = 1
        }
        insertBacklog(count: 25, bookPrefix: "later", idPrefix: "later", startingAt: 50_000, in: context)
        try context.save()
        let client = DrainStubClient(failing: "refused-")
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        let left = try allRows(context).map(\.mutationId)
        #expect(left.count == failedHead)
        #expect(left.allSatisfy { $0.hasPrefix("failed-") }, "every later row applied in the same pass")
        #expect(engine.status.phase == .error)
        #expect(engine.status.pendingCount == failedHead)
    }

    @Test("a page of nothing but blocked rows does not end the pass")
    @MainActor
    func aFullyBlockedPageDoesNotEndThePass() async throws {
        let (container, context) = try makeBudgetContext()
        for index in 0...SyncStore.drainPageSize {
            insertBudgetCursor(
                id: "stream-\(index)",
                bookID: "one-book",
                createdAt: Date(timeIntervalSince1970: 1_000 + TimeInterval(index)),
                in: context
            )
        }
        insertBudgetCursor(
            id: "independent", bookID: "other", createdAt: Date(timeIntervalSince1970: 90_000), in: context
        )
        try context.save()
        let client = DrainStubClient(failing: "one-book")
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(fetchBudgetRow("independent", from: context) == nil)
        #expect(await client.paths.filter { $0.contains("one-book") }.count == 1)
    }

    @Test("a row written behind the cursor during a pass still drains in that pass, and a clean pass ends idle")
    @MainActor
    func aRowWrittenBehindTheCursorDrainsInThePass() async throws {
        let (container, context) = try makeBudgetContext()
        insertBacklog(count: 3, startingAt: 5_000, in: context)
        try context.save()
        // Older than every row the pass has already paged past.
        let client = DrainStubClient(onFirstDispatch: { [container] in
            try await MainActor.run {
                let writer = ModelContext(container)
                writer.insert(PendingMutation(
                    mutationId: "behind",
                    userId: "account-a",
                    kindRaw: MutationKind.progressCursor.rawValue,
                    payloadJSON: "{\"bookId\":\"book-behind\",\"chapterId\":\"ch-1\"}",
                    createdAt: Date(timeIntervalSince1970: 1)
                ))
                try writer.save()
            }
        })
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(try allRows(context).isEmpty)
        #expect(await client.callCount == 4)
        #expect(engine.status.phase == .idle)
    }

    @Test("a row held by this pass releases its stream on the next sweep, which is when a later pass would")
    @MainActor
    func aQuarantinedRowReleasesItsStreamOnTheNextSweep() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(
            id: "unreadable", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        ).payloadJSON = #"{"bookId":"book-1"}"#
        insertBudgetCursor(
            id: "dependent", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 2_000), in: context
        )
        try context.save()
        let client = DrainStubClient()
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(fetchBudgetRow("unreadable", from: context)?.status == .quarantined)
        #expect(fetchBudgetRow("dependent", from: context) == nil)
        #expect(await client.callCount == 1)
        #expect(engine.status.phase == .idle)
        #expect(engine.status.pendingCount == 0)
        #expect(engine.status.quarantinedCount == 1)
    }

    @Test("a drain over an empty outbox ends idle and claims no sync it did not do")
    @MainActor
    func emptyOutboxClaimsNoSync() async throws {
        let (container, _) = try makeBudgetContext()
        let engine = SyncEngine(apiClient: DrainStubClient(), container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(engine.status.phase == .idle)
        #expect(engine.status.lastSyncedDate == nil)
    }

    /// Invariant 3's end-of-pass rule, read on its own: the base published
    /// `.error` whenever drainable rows remained, so a backlog that was only long
    /// (a row written while the pass finished) read as "Sync failed".
    @Test("a pass that ends with drainable rows and no failure reads syncing; only a failure makes it .error")
    func endOfPassPhaseNamesAFailureOnlyWhenThereIsOne() {
        #expect(SyncEngine.finalPhase(drainable: 2, failure: nil) == .syncing, "a backlog still draining is not an error")
        #expect(SyncEngine.finalPhase(drainable: 2, failure: .server) == .error)
        #expect(SyncEngine.finalPhase(drainable: 1, failure: .idempotencyInProgress) == .error)
        #expect(SyncEngine.finalPhase(drainable: 0, failure: nil) == .idle)
        #expect(SyncEngine.finalPhase(drainable: 0, failure: .server) == .idle, "nothing drainable left is idle")
    }

    /// The same rule where the engine publishes it: the end of a pass, from the
    /// journal counts it read. A clean pass that still finds two drainable rows
    /// (written after its last sweep) publishes `.syncing` with no failure code
    /// and owes the re-trigger a pass; the base rule published `.error` here.
    @Test("the engine publishes a clean pass that leaves drainable rows as syncing, and owes it a retry")
    @MainActor
    func engineEndsACleanPassWithDrainableRowsAsSyncing() async throws {
        let (container, _) = try makeBudgetContext()
        let engine = SyncEngine(apiClient: DrainStubClient(), container: container)
        let leftBehind = OutboxCounts(drainable: 2, quarantined: 1, retryExhausted: 1)

        let clean = await engine.publishPassEnd(counts: leftBehind, failure: nil, paused: false, appliedCount: 3)
        #expect(clean == .owesRetry)
        #expect(engine.status.phase == .syncing, "a backlog still draining is not Sync failed")
        #expect(engine.status.pendingCount == 2)
        #expect(engine.status.lastError == nil)
        #expect(engine.status.quarantinedCount == 1)

        let failed = await engine.publishPassEnd(counts: leftBehind, failure: .server, paused: false, appliedCount: 0)
        #expect(failed == .owesRetry)
        #expect(engine.status.phase == .error)
        #expect(engine.status.lastError == MutationFailureCode.server.rawValue)

        let drained = await engine.publishPassEnd(
            counts: OutboxCounts(drainable: 0, quarantined: 1, retryExhausted: 1),
            failure: nil,
            paused: false,
            appliedCount: 1
        )
        #expect(drained == .drained)
        #expect(engine.status.phase == .idle)
        #expect(engine.status.lastSyncedDate != nil)
    }

    // MARK: - W4 hand-off: a `.error` phase keeps its sentence

    @Test("a pass that leaves a failed row ends in .error with that failure's code still published")
    @MainActor
    func failedPassKeepsItsFailureCode() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(
            id: "refused", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        try context.save()
        let engine = SyncEngine(apiClient: DrainStubClient(failing: "book-1"), container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(engine.status.phase == .error)
        #expect(engine.status.pendingCount == 1)
        #expect(engine.status.lastError == MutationFailureCode.forbidden.rawValue)
    }

    @Test("an auth pause keeps its code through the final status")
    @MainActor
    func authPauseKeepsItsCode() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(
            id: "paused", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        try context.save()
        let engine = SyncEngine(apiClient: BudgetAlwaysThrowingClient(.unauthenticated), container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(engine.status.phase == .error)
        #expect(engine.status.lastError == MutationFailureCode.authentication.rawValue)
    }

    @Test("a later clean pass clears the failure code")
    @MainActor
    func cleanPassClearsTheFailureCode() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(
            id: "refused", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        try context.save()
        let failing = SyncEngine(apiClient: DrainStubClient(failing: "book-1"), container: container)
        await failing.drainAndWait(userId: "account-a")
        #expect(failing.status.lastError != nil)

        let engine = SyncEngine(apiClient: DrainStubClient(), container: container)
        await engine.drainAndWait(userId: "account-a")

        #expect(engine.status.phase == .idle)
        #expect(engine.status.lastError == nil)
        #expect(engine.status.lastSyncedDate != nil)
    }

    // MARK: - Pass budget (N x D)

    @Test("when nothing can reach the server the pass stops after the limit: untouched rows spend no attempt")
    @MainActor
    func connectivityFailuresEndThePassEarly() async throws {
        let (container, context) = try makeBudgetContext()
        insertBacklog(count: 20, in: context)
        try context.save()
        let clock = BudgetManualClock()
        let client = DrainStubClient(failing: "book-", with: .offline)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        let rows = try allRows(context)
        let attempted = rows.filter { $0.attemptCount > 0 }
        #expect(attempted.count == SyncEngine.passWideFailureLimit)
        #expect(rows.filter { $0.status == .pending }.count == 20 - SyncEngine.passWideFailureLimit)
        #expect(await client.callCount == SyncEngine.passWideFailureLimit * 3, "three in-pass attempts per row")
        #expect(engine.status.phase == .error)
        #expect(engine.status.lastError == MutationFailureCode.offline.rawValue)
        #expect(engine.status.pendingCount == 20)
    }

    @Test("an applied row between connectivity failures resets the pass budget")
    @MainActor
    func anAppliedRowResetsThePassBudget() async throws {
        let (container, context) = try makeBudgetContext()
        // Odd rows are refused for connectivity, even rows apply: the server is
        // reachable, so the pass must walk all of them.
        for index in 0..<8 {
            insertBudgetCursor(
                id: "row-\(index)",
                bookID: index.isMultiple(of: 2) ? "fine-\(index)" : "flaky-\(index)",
                createdAt: Date(timeIntervalSince1970: 1_000 + TimeInterval(index)),
                in: context
            )
        }
        try context.save()
        let clock = BudgetManualClock()
        let client = DrainStubClient(failing: "flaky-", with: .offline)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        let left = try allRows(context)
        #expect(left.count == 4, "every reachable row applied")
        #expect(left.allSatisfy { $0.attemptCount == 1 }, "and every flaky row got its attempt")
    }
}
