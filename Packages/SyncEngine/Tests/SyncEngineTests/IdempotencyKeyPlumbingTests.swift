import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// Adversarial acceptance for WP-IDEMPOTENCY-01 (client half).
///
/// Proves the stable client mutation identity (`PendingMutation.mutationId`,
/// minted once at enqueue and persisted with the journal entry) is transmitted
/// on the wire as the `Idempotency-Key` header, is reused **verbatim** on every
/// retry of the same journal entry, and survives client re-instantiation
/// (kill/restart) because it lives in the durable outbox, not in memory.
@Suite("Idempotency key plumbing", .serialized)
struct IdempotencyKeyPlumbingTests {

    // MARK: - Client-side retry dedup

    @Test("the same journal entry retried across drain passes carries one stable key")
    @MainActor
    func retriedJournalEntryReusesOneKey() async throws {
        let container = idempotencyContainer
        let context = try freshIdempotencyContext(container)
        let mutation = insertSavedToggleRow(id: "idem-retry", in: context)
        let stableID = mutation.mutationId
        try context.save()

        // A non-retryable transport failure ends each drain pass after exactly
        // one wire attempt (no `withAsyncRetry` backoff sleep) and leaves the
        // row in the outbox, so a fresh pass re-dispatches the SAME entry.
        let client = KeyCapturingClient(failWith: .forbidden)
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")
        await engine.drainAndWait(userId: "account-a")

        let keys = await client.capturedKeys
        #expect(keys.count == 2)
        // Same journal entry, retried => identical key on every wire attempt.
        #expect(keys == [stableID, stableID])
        // The wire key IS the persisted journal identity, never re-minted.
        #expect(keys.allSatisfy { $0 == stableID })
    }

    @Test("an applied durable write stamps the journal identity as the wire key")
    @MainActor
    func appliedWriteStampsKey() async throws {
        let container = idempotencyContainer
        let context = try freshIdempotencyContext(container)
        let mutation = insertSavedToggleRow(id: "idem-applied", in: context)
        let stableID = mutation.mutationId
        try context.save()

        let client = KeyCapturingClient(responseJSON: "{\"savedBookIds\":[]}")
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        let keys = await client.capturedKeys
        #expect(keys == [stableID])
        // Applied => the outbox row is consumed exactly once.
        #expect(fetchIdempotencyMutation(stableID, from: context) == nil)
    }

    // MARK: - Kill / restart survival

    @Test("the wire key survives client kill/restart because it is persisted")
    @MainActor
    func keySurvivesClientRestart() async throws {
        let container = idempotencyContainer
        let context = try freshIdempotencyContext(container)
        let mutation = insertSavedToggleRow(id: "idem-restart", in: context)
        let stableID = mutation.mutationId
        try context.save()

        // First engine instance drains and fails (row stays in the durable outbox).
        let firstClient = KeyCapturingClient(failWith: .forbidden)
        let firstEngine = SyncEngine(apiClient: firstClient, container: container)
        await firstEngine.drainAndWait(userId: "account-a")
        let firstKeys = await firstClient.capturedKeys
        #expect(firstKeys == [stableID])

        // Simulate a process kill/restart: a brand-new engine, no shared in-memory
        // state, pointed at the SAME durable container.
        let secondClient = KeyCapturingClient(responseJSON: "{\"savedBookIds\":[]}")
        let secondEngine = SyncEngine(apiClient: secondClient, container: container)
        await secondEngine.drainAndWait(userId: "account-a")

        let secondKeys = await secondClient.capturedKeys
        // The post-restart wire attempt reuses the ORIGINAL persisted identity —
        // it was never held in memory, so it cannot have been re-minted.
        #expect(secondKeys == [stableID])
        #expect(fetchIdempotencyMutation(stableID, from: context) == nil)
    }
}

// MARK: - Test doubles & helpers

/// Records the `Idempotency-Key` of every endpoint it is asked to send, and can
/// fail the first calls with a chosen error to force a client-side retry.
private actor KeyCapturingClient: APIClientProtocol {
    private(set) var capturedKeys: [String?] = []
    private let failWith: AppError?
    private let responseJSON: String

    init(failWith: AppError? = nil, responseJSON: String = "{\"savedBookIds\":[]}") {
        self.failWith = failWith
        self.responseJSON = responseJSON
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        capturedKeys.append(endpoint.idempotencyKey)
        if let failWith {
            throw failWith
        }
        return try JSONDecoder().decode(T.self, from: Data(responseJSON.utf8))
    }
}

// swiftlint:disable:next force_try
private let idempotencyContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV7.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
private func freshIdempotencyContext(_ container: ModelContainer) throws -> ModelContext {
    let context = container.mainContext
    try context.delete(model: PendingMutation.self)
    try context.save()
    return context
}

@MainActor
@discardableResult
private func insertSavedToggleRow(
    id: String,
    userID: String = "account-a",
    bookID: String = "book-a",
    in context: ModelContext
) -> PendingMutation {
    let mutation = PendingMutation(
        mutationId: id,
        userId: userID,
        kindRaw: MutationKind.savedToggle.rawValue,
        payloadJSON: "{\"bookId\":\"\(bookID)\",\"saved\":true}"
    )
    context.insert(mutation)
    return mutation
}

@MainActor
private func fetchIdempotencyMutation(
    _ mutationID: String,
    from context: ModelContext
) -> PendingMutation? {
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}
