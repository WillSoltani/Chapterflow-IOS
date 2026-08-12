import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// MARK: - CausalOrderingTests
//
// Adversarial acceptance for WP-SYNC-03 (AMEND-SYNC-03).
//
// A causal stream is `userId + entity scope`. Within one stream a non-applied
// earlier mutation MUST block later dependent mutations from dispatching, while
// independent streams proceed. Only `applied`/`already-applied` may delete a row.
@Suite("Causal ordering", .serialized)
struct CausalOrderingTests {

    // MARK: - Red proof (b): failed predecessor blocks dependent, independent proceeds

    @Test("a failed earlier cursor blocks the dependent later cursor; another book proceeds")
    @MainActor
    func failedPredecessorBlocksDependentSameStream() async throws {
        let container = causalContainer
        let context = try freshCausalContext()
        // Same causal stream (book-1): A must apply before B, or B's cursor would
        // clobber the server with a stale position on a later retry.
        insertCursor(id: "A-book1-ch1", bookID: "book-1", chapterID: "ch-1",
                     createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        insertCursor(id: "B-book1-ch2", bookID: "book-1", chapterID: "ch-2",
                     createdAt: Date(timeIntervalSince1970: 2_000), in: context)
        // Independent stream (book-2): must NOT be blocked by book-1's failure.
        insertCursor(id: "C-book2-ch1", bookID: "book-2", chapterID: "ch-1",
                     createdAt: Date(timeIntervalSince1970: 3_000), in: context)
        try context.save()

        // Fails only the FIRST call it receives (the FIFO-earliest = A); every
        // later call succeeds. Deterministic because the drain is serial FIFO.
        let client = FailFirstCallClient()
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        // A failed and is retained.
        let rowA = try #require(fetchMutation("A-book1-ch1", from: context))
        #expect(rowA.status == .failed)
        // B is the dependent later mutation in the SAME stream: it must NOT have
        // been dispatched, and must remain durable and untouched.
        let rowB = try #require(fetchMutation("B-book1-ch2", from: context))
        #expect(rowB.status == .pending)
        #expect(rowB.attemptCount == 0)
        // C is an independent stream: it proceeds and is applied (deleted).
        #expect(fetchMutation("C-book2-ch1", from: context) == nil)
        // Exactly two transports: A (fails) and C (succeeds). B never dispatched.
        #expect(await client.callCount == 2)
    }

    // MARK: - (b') independent streams both drain when an unrelated one fails

    @Test("independent failing stream does not block a parallel independent stream")
    @MainActor
    func independentStreamsAreNotCrossBlocked() async throws {
        let container = causalContainer
        let context = try freshCausalContext()
        insertCursor(id: "x-book1", bookID: "book-1", chapterID: "ch-1",
                     createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        insertCursor(id: "y-book2", bookID: "book-2", chapterID: "ch-1",
                     createdAt: Date(timeIntervalSince1970: 2_000), in: context)
        try context.save()

        let client = FailFirstCallClient()
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        // book-1 failed and is retained; book-2 (independent) still applied.
        let bookOne = try #require(fetchMutation("x-book1", from: context))
        #expect(bookOne.status == .failed)
        #expect(fetchMutation("y-book2", from: context) == nil)
        #expect(await client.callCount == 2)
    }

    // MARK: - (d) account A -> sign-out -> B mid-drain isolation

    @Test("an account B drain never dispatches account A rows and retains them")
    @MainActor
    func accountBDrainNeverTouchesAccountARows() async throws {
        let container = causalContainer
        let context = try freshCausalContext()
        insertCursor(id: "A-owned", userID: "account-a", bookID: "book-1", chapterID: "ch-1",
                     in: context)
        insertCursor(id: "B-owned", userID: "account-b", bookID: "book-9", chapterID: "ch-1",
                     in: context)
        try context.save()

        let client = AlwaysApplyClient()
        let engine = SyncEngine(apiClient: client, container: container)

        // Account A signs out mid-flight; account B signs in and drains.
        await engine.drainAndWait(userId: "account-b")

        // B's row applied (deleted). A's row is retained, pending, never dispatched.
        #expect(fetchMutation("B-owned", from: context) == nil)
        let accountA = try #require(fetchMutation("A-owned", from: context))
        #expect(accountA.status == .pending)
        #expect(accountA.attemptCount == 0)
    }

    // MARK: - No-silent-loss: terminal-error policy moves a stuck row to quarantine

    @Test("a persistently failing mutation is quarantined (not deleted) and counted")
    @MainActor
    func persistentFailureBecomesCountedQuarantineNotLoss() async throws {
        let container = causalContainer
        let context = try freshCausalContext()
        insertCursor(id: "stuck", bookID: "book-1", chapterID: "ch-1", in: context)
        try context.save()

        // Non-retryable error on every call: fails once per drain pass, no backoff.
        let client = AlwaysFailClient()
        let engine = SyncEngine(apiClient: client, container: container)

        // Drain up to the terminal retry ceiling. Each pass records one failure.
        let ceiling = SyncStore.defaultTerminalRetryCeiling
        for _ in 0..<ceiling {
            await engine.drainAndWait(userId: "account-a")
        }

        // The row is HELD in quarantine (never deleted), with a closed safe code.
        let row = try #require(fetchMutation("stuck", from: context))
        #expect(row.status == .quarantined)
        #expect(row.lastError == MutationQuarantineReason.terminalRetryExhausted.safeCode)
        #expect(row.attemptCount == ceiling)
        // Count is exposed via API and observable status — no silent loss.
        #expect(await engine.quarantinedMutationCount(userId: "account-a") == 1)
        #expect(engine.status.quarantinedCount == 1)
        // A further drain does not resurrect or retry the quarantined row.
        let callsBefore = await client.callCount
        await engine.drainAndWait(userId: "account-a")
        #expect(await client.callCount == callsBefore)
    }
}

// MARK: - Fixtures

// swiftlint:disable:next force_try
private let causalContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV7.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
private func freshCausalContext() throws -> ModelContext {
    let context = causalContainer.mainContext
    try context.delete(model: PendingMutation.self)
    try context.save()
    return context
}

@MainActor
private func fetchMutation(_ mutationID: String, from context: ModelContext) -> PendingMutation? {
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}

@discardableResult
@MainActor
private func insertCursor(
    id: String,
    userID: String = "account-a",
    bookID: String,
    chapterID: String,
    createdAt: Date = Date(),
    in context: ModelContext
) -> PendingMutation {
    let mutation = PendingMutation(
        mutationId: id,
        userId: userID,
        kindRaw: MutationKind.progressCursor.rawValue,
        payloadJSON: "{\"bookId\":\"\(bookID)\",\"chapterId\":\"\(chapterID)\"}",
        createdAt: createdAt
    )
    context.insert(mutation)
    return mutation
}

/// Throws a terminal (non-retryable, no-backoff) error on the FIRST call and
/// succeeds on every subsequent call. Serial FIFO drain makes this deterministic.
private actor FailFirstCallClient: APIClientProtocol {
    private(set) var callCount = 0

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        callCount += 1
        if callCount == 1 {
            throw AppError.invalidInput("server rejected")
        }
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
}

/// Applies every dispatch. Used to prove cross-account isolation without failure.
private actor AlwaysApplyClient: APIClientProtocol {
    private(set) var callCount = 0

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        callCount += 1
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
}

/// Throws a terminal (non-retryable, no-backoff) error on every call.
private actor AlwaysFailClient: APIClientProtocol {
    private(set) var callCount = 0

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        callCount += 1
        throw AppError.invalidInput("server rejected")
    }
}
