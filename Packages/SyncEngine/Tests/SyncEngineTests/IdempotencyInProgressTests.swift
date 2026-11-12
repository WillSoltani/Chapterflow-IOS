import CoreKit
import Foundation
@testable import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// CL-073 (invariants 7, 8). Fixture copied from backend main
// `app/app/api/book/me/reading-sessions/route.ts:167-174`, which answers a
// concurrent duplicate with status 409, this envelope and no `Retry-After`
// (`bookErr`, `_lib/http.ts:141-153`, passes no headers). The deployed route
// (`ef6f6a7ee`) has no dedupe: this answer starts at the W8 backend deploy.
private let inProgressBody = #"""
{"error":{"code":"idempotency_in_progress","message":"A prior identical request is still being processed. Please retry shortly.","requestId":"req-409"}}
"""#

/// The error `APIClient` raises for that response, through the real mapper.
private let inProgress409 = ErrorMapper.map(status: 409, data: Data(inProgressBody.utf8), retryAfter: nil)

private actor InProgressClient: APIClientProtocol {
    private let clock: BudgetManualClock
    private var answersLeft: Int
    private(set) var paths: [String] = []
    private(set) var sendTimes: [Duration] = []
    private let inProgressFragment: String?

    init(clock: BudgetManualClock, answers: Int, on fragment: String? = nil) {
        self.clock = clock
        answersLeft = answers
        inProgressFragment = fragment
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        paths.append(endpoint.path)
        sendTimes.append(clock.now.offset)
        if answersLeft > 0, inProgressFragment.map(endpoint.path.contains) ?? true {
            answersLeft -= 1
            throw inProgress409
        }
        return try JSONDecoder().decode(T.self, from: Data(#"{"card":{"cardId":"card-1"}}"#.utf8))
    }
}

private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

@Suite("Idempotency in progress", .serialized, .timeLimit(.minutes(2)))
struct IdempotencyInProgressTests {

    @Test("the fixture maps to .server(idempotency_in_progress), which the in-pass retry still honours")
    func fixtureMapsToTheCodeTheEngineRecognises() throws {
        guard case let .server(code, _, _, refusal) = inProgress409 else {
            Issue.record("expected .server, got \(inProgress409)")
            return
        }
        #expect(code == "idempotency_in_progress")
        #expect(refusal == nil)
        #expect(SyncEngine.isRetryableDispatchFailure(inProgress409))
    }

    @Test("20 answers of 409 idempotency_in_progress spend no attempt, quarantine nothing, stage no outcome; the 200 removes the row")
    @MainActor
    func inProgress409NeverIncrementsAttemptsOrQuarantines() async throws {
        let (container, context) = try makeBudgetContext()
        let grade = try PendingMutation.make(
            mutationId: "grade", userId: "account-a", kind: .reviewGrade,
            payload: ReviewGradePayload(cardId: "card-1", rating: 3)
        )
        context.insert(grade)
        try context.save()
        let subject = MutationOutcomeSubject(userId: "account-a", kind: .reviewGrade, subjectId: "card-1")
        let clock = BudgetManualClock()
        let client = InProgressClient(clock: clock, answers: 20)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)
        let peakAttempts = PeakAttempts()

        await driveToCompletion(clock: clock, maxAdvances: 400) {
            await engine.triggerDrain(userId: "account-a")
            _ = await eventually {
                await MainActor.run {
                    let reader = ModelContext(container)
                    // The ledger first: the outcome and the row's removal land in
                    // one save, so an outcome read here with the row still there
                    // afterwards was staged while the row was owed.
                    let outcome = MutationOutcomeLedger.record(for: subject, in: reader)
                    let row = try? reader.fetch(FetchDescriptor<PendingMutation>()).first
                    peakAttempts.observe(
                        attempts: row?.attemptCount ?? 0,
                        status: row?.status,
                        outcome: row == nil ? nil : outcome
                    )
                    return row == nil
                }
            }
        }

        #expect(peakAttempts.attempts == 0, "no pass moved the row toward quarantine")
        #expect(!peakAttempts.sawQuarantine)
        #expect(!peakAttempts.sawOutcomeBeforeTheAnswer, "no ledger outcome while the answer is 409")
        #expect(fetchBudgetRow("grade", from: context) == nil, "removed after the 200")
        #expect(await client.paths.count == 21)
        let record = MutationOutcomeLedger.record(for: subject, in: ModelContext(container))
        #expect(record?.outcome == .applied)
        // Backoff kept retrying past the server's stale-reservation window
        // (IDEMPOTENCY_STALE_RESERVATION_MS = 120 s, backend idempotency-core.ts:38).
        let lastSend = try #require(await client.sendTimes.last)
        #expect(lastSend > .seconds(120))
    }

    @Test("a row answered 409 leaves inflight, stays drainable, and holds its stream for the rest of the pass")
    @MainActor
    func inProgressHoldsTheStreamNotThePass() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(
            id: "first", bookID: "book-busy", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        insertBudgetCursor(
            id: "second", bookID: "book-busy", createdAt: Date(timeIntervalSince1970: 2_000), in: context
        )
        insertBudgetCursor(
            id: "other", bookID: "book-free", createdAt: Date(timeIntervalSince1970: 3_000), in: context
        )
        try context.save()
        let clock = BudgetManualClock()
        // Three answers: the row's three in-pass attempts, all 409.
        let client = InProgressClient(clock: clock, answers: 3, on: "book-busy")
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        let first = try #require(fetchBudgetRow("first", from: context))
        #expect(first.status == .pending, "back to drainable, never left inflight or failed")
        #expect(first.attemptCount == 0)
        #expect(first.lastError == nil)
        let second = try #require(fetchBudgetRow("second", from: context))
        #expect(second.status == .pending)
        #expect(fetchBudgetRow("other", from: context) == nil, "an independent stream kept draining")
        #expect(await client.paths.filter { $0.contains("book-busy") }.count == 3, "withAsyncRetry's three attempts")
        #expect(engine.status.phase == .error)
        #expect(engine.status.pendingCount == 2)
        #expect(engine.status.lastError == "sync.failure.idempotency_in_progress")
        #expect(SyncFailureVocabulary.failureCodes.contains("sync.failure.idempotency_in_progress"))
    }

    @Test("the classification is on the code: another 409 still spends an attempt")
    @MainActor
    func anotherConflictStillSpendsAnAttempt() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(
            id: "conflict", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        try context.save()
        let conflict = ErrorMapper.map(
            status: 409,
            data: Data(#"{"error":{"code":"conflict","message":"No.","requestId":"r"}}"#.utf8),
            retryAfter: nil
        )
        let clock = BudgetManualClock()
        let client = BudgetAlwaysThrowingClient(conflict)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        let row = try #require(fetchBudgetRow("conflict", from: context))
        #expect(row.attemptCount == 1)
        #expect(row.status == .failed)
    }

    @Test("a row already spent keeps its count through a 409: nothing is refunded either")
    @MainActor
    func aSpentRowKeepsItsCount() async throws {
        let (container, context) = try makeBudgetContext()
        let row = insertBudgetCursor(
            id: "spent", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        row.statusRaw = MutationStatus.failed.rawValue
        row.attemptCount = 7
        row.lastError = MutationFailureCode.server.rawValue
        try context.save()
        let clock = BudgetManualClock()
        let client = InProgressClient(clock: clock, answers: 3)
        let engine = SyncEngine(apiClient: client, container: container, clock: clock)

        await driveToCompletion(clock: clock) {
            await engine.drainAndWait(userId: "account-a")
        }

        let after = try #require(fetchBudgetRow("spent", from: context))
        #expect(after.attemptCount == 7)
        #expect(after.status == .pending)
        #expect(after.lastError == MutationFailureCode.server.rawValue, "the row's last real failure is kept")
    }
}

/// Samples the row while the drive runs.
@MainActor
private final class PeakAttempts {
    private(set) var attempts = 0
    private(set) var sawQuarantine = false
    private(set) var sawOutcomeBeforeTheAnswer = false

    func observe(attempts: Int, status: MutationStatus?, outcome: MutationOutcomeRecord?) {
        self.attempts = max(self.attempts, attempts)
        sawQuarantine = sawQuarantine || status == .quarantined
        sawOutcomeBeforeTheAnswer = sawOutcomeBeforeTheAnswer || outcome != nil
    }
}
