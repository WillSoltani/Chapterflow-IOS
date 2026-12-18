import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// CL-078 (invariants 11, 12): Try Again re-queues only rows held at the retry
// ceiling, and the ledger stops saying "terminal" about work that is owed again.

private actor RetryClient: APIClientProtocol {
    private(set) var paths: [String] = []
    private var error: AppError?

    init(failingWith error: AppError? = nil) { self.error = error }

    func setError(_ error: AppError?) { self.error = error }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        paths.append(endpoint.path)
        if let error { throw error }
        return try JSONDecoder().decode(T.self, from: Data(#"{"card":{"cardId":"card-1"}}"#.utf8))
    }
}

@MainActor
private func exhaustedGrade(_ id: String, card: String, in context: ModelContext) throws {
    let row = try PendingMutation.make(
        mutationId: id, userId: "account-a", kind: .reviewGrade,
        payload: ReviewGradePayload(cardId: card, rating: 3)
    )
    row.attemptCount = SyncStore.defaultTerminalRetryCeiling - 1
    context.insert(row)
    try context.save()
}

@MainActor
private func heldRow(
    _ id: String,
    reason: MutationQuarantineReason,
    kindRaw: String = MutationKind.progressCursor.rawValue,
    payload: String = "not-json",
    in context: ModelContext
) {
    let row = PendingMutation(
        mutationId: id, userId: "account-a", kindRaw: kindRaw, payloadJSON: payload,
        attemptCount: 2, lastError: reason.safeCode, statusRaw: MutationStatus.quarantined.rawValue
    )
    context.insert(row)
}

private let grade1 = MutationOutcomeSubject(userId: "account-a", kind: .reviewGrade, subjectId: "card-1")

@Suite("Quarantine retry", .serialized, .timeLimit(.minutes(1)))
struct QuarantineRetryTests {

    @Test("Try Again re-queues only the retry-exhausted row: it applies and reads applied; the malformed row stays held")
    @MainActor
    func userRetryRequeuesOnlyRetryExhaustedRows() async throws {
        let (container, context) = try makeBudgetContext()
        try exhaustedGrade("exhausted", card: "card-1", in: context)
        let failing = RetryClient(failingWith: .forbidden)
        let engine = SyncEngine(apiClient: failing, container: container)
        await engine.drainAndWait(userId: "account-a")
        let exhausted = try #require(fetchBudgetRow("exhausted", from: context))
        #expect(exhausted.status == .quarantined, "the ceiling held it")
        #expect(MutationOutcomeLedger.record(for: grade1, in: ModelContext(container))?.outcome == .terminal)
        heldRow("malformed", reason: .malformedPayload, in: context)
        try context.save()
        await failing.setError(nil)

        let requeued = await engine.retryHeldWrites(userId: "account-a")

        #expect(requeued == 1)
        #expect(fetchBudgetRow("exhausted", from: context) == nil, "applied and removed")
        #expect(MutationOutcomeLedger.record(for: grade1, in: ModelContext(container))?.outcome == .applied)
        let malformed = try #require(fetchBudgetRow("malformed", from: context))
        #expect(malformed.status == .quarantined)
        #expect(malformed.lastError == MutationQuarantineReason.malformedPayload.safeCode)
        #expect(malformed.attemptCount == 2)
        #expect(await failing.paths.count == 2, "one failing send, one accepted send, none for the malformed row")
        #expect(engine.status.quarantinedCount == 1)
        #expect(engine.status.retryableQuarantinedCount == 0)
    }

    @Test("every structural reason stays held, with its attempt count and code, and is never counted retryable", arguments: [
        MutationQuarantineReason.unknownKind, .malformedPayload, .missingRequiredField,
        .unsupportedPayloadVersion, .ambiguousLocalDuplicate, .unrepresentableOnDeployedContract
    ])
    @MainActor
    func structuralRowsStayHeld(reason: MutationQuarantineReason) async throws {
        let (container, context) = try makeBudgetContext()
        heldRow("structural", reason: reason, in: context)
        try context.save()
        let client = RetryClient()
        let engine = SyncEngine(apiClient: client, container: container)

        let requeued = await engine.retryHeldWrites(userId: "account-a")

        #expect(requeued == 0)
        let row = try #require(fetchBudgetRow("structural", from: context))
        #expect(row.status == .quarantined)
        #expect(row.lastError == reason.safeCode)
        #expect(row.attemptCount == 2)
        #expect(await client.paths.isEmpty)
        #expect(engine.status.quarantinedCount == 1)
        #expect(engine.status.retryableQuarantinedCount == 0)
    }

    @Test("the status says how many held rows a retry could land, on every pass exit")
    @MainActor
    func statusCountsRetryableRows() async throws {
        let (container, context) = try makeBudgetContext()
        heldRow("exhausted", reason: .terminalRetryExhausted, in: context)
        heldRow("exhausted-2", reason: .terminalRetryExhausted, in: context)
        heldRow("structural", reason: .unknownKind, in: context)
        try context.save()
        let engine = SyncEngine(apiClient: RetryClient(), container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(engine.status.quarantinedCount == 3)
        #expect(engine.status.retryableQuarantinedCount == 2)
        #expect(engine.status.phase == .idle)
    }

    @Test("a re-queued row carries a fresh attempt budget and no stale error, and keeps its mutationId")
    @MainActor
    func requeueResetsTheBudget() async throws {
        let (container, context) = try makeBudgetContext()
        let row = insertBudgetCursor(
            id: "held", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        row.statusRaw = MutationStatus.quarantined.rawValue
        row.attemptCount = SyncStore.defaultTerminalRetryCeiling
        row.lastError = MutationQuarantineReason.terminalRetryExhausted.safeCode
        try context.save()

        let store = SyncStore(modelContainer: container)
        #expect(try await store.requeueRetryExhaustedMutations(userId: "account-a") == 1)

        let after = try #require(fetchBudgetRow("held", from: ModelContext(container)))
        #expect(after.status == .pending)
        #expect(after.attemptCount == 0)
        #expect(after.lastError == nil)
    }

    @Test("while a re-queued row is owed again no reader sees the old terminal verdict")
    @MainActor
    func requeueWithdrawsTheTerminalVerdict() async throws {
        let (container, context) = try makeBudgetContext()
        try exhaustedGrade("exhausted", card: "card-1", in: context)
        let engine = SyncEngine(apiClient: RetryClient(failingWith: .forbidden), container: container)
        await engine.drainAndWait(userId: "account-a")
        #expect(MutationOutcomeLedger.record(for: grade1, in: ModelContext(container))?.outcome == .terminal)

        let store = SyncStore(modelContainer: container)
        try await store.requeueRetryExhaustedMutations(userId: "account-a")

        #expect(MutationOutcomeLedger.record(for: grade1, in: ModelContext(container)) == nil)
    }

    @Test("a verdict a later row of the same subject earned is left alone")
    @MainActor
    func requeueLeavesAnotherRowsVerdict() async throws {
        let (container, context) = try makeBudgetContext()
        heldRow(
            "older", reason: .terminalRetryExhausted, kindRaw: MutationKind.reviewGrade.rawValue,
            payload: #"{"cardId":"card-1","rating":3}"#, in: context
        )
        MutationOutcomeLedger.stage(.applied, mutationId: "newer", for: grade1, in: context)
        try context.save()

        let store = SyncStore(modelContainer: container)
        try await store.requeueRetryExhaustedMutations(userId: "account-a")

        let record = MutationOutcomeLedger.record(for: grade1, in: ModelContext(container))
        #expect(record?.mutationId == "newer")
        #expect(record?.outcome == .applied)
    }

    @Test("Try Again touches this account only")
    @MainActor
    func retryIsAccountScoped() async throws {
        let (container, context) = try makeBudgetContext()
        let other = PendingMutation(
            mutationId: "other-account", userId: "account-b",
            kindRaw: MutationKind.progressCursor.rawValue,
            payloadJSON: #"{"bookId":"b","chapterId":"c"}"#,
            lastError: MutationQuarantineReason.terminalRetryExhausted.safeCode,
            statusRaw: MutationStatus.quarantined.rawValue
        )
        context.insert(other)
        try context.save()
        let client = RetryClient()
        let engine = SyncEngine(apiClient: client, container: container)

        #expect(await engine.retryHeldWrites(userId: "account-a") == 0)

        #expect(fetchBudgetRow("other-account", from: context)?.status == .quarantined)
        #expect(await client.paths.isEmpty)
    }

    @Test("Try Again after stop() does nothing")
    @MainActor
    func retryAfterStopDoesNothing() async throws {
        let (container, context) = try makeBudgetContext()
        heldRow(
            "held", reason: .terminalRetryExhausted, kindRaw: MutationKind.progressCursor.rawValue,
            payload: #"{"bookId":"b","chapterId":"c"}"#, in: context
        )
        try context.save()
        let client = RetryClient()
        let engine = SyncEngine(apiClient: client, container: container)
        await engine.stop()

        #expect(await engine.retryHeldWrites(userId: "account-a") == 0)

        #expect(fetchBudgetRow("held", from: context)?.status == .quarantined)
        #expect(await client.paths.isEmpty)
    }
}
