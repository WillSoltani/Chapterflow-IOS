import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// MARK: - WP-REVIEW-01 round 3: the dispatcher records what the server said
//
// The engine is the only party that ever hears the server's answer. It then
// deletes the row on acceptance and quarantines it on refusal — after which no
// one else can tell those two apart, and a component that did not watch the pass
// cannot tell that anything happened at all. So the answer is written down here,
// in the same save that changes the row, in the SYNC-03 vocabulary the engine
// already classifies outcomes with.

@Suite("Mutation outcome recording", .serialized)
struct MutationOutcomeRecordingTests {

    // MARK: Harness

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV8.models)
        return try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    private actor GradeClient: APIClientProtocol {
        private let error: AppError?
        private(set) var callCount = 0

        init(error: AppError? = nil) { self.error = error }

        func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
            _ = endpoint
            callCount += 1
            if let error { throw error }
            return try JSONDecoder().decode(
                T.self, from: Data("{\"card\":{\"cardId\":\"card-1\"}}".utf8)
            )
        }
    }

    private func insertGrade(
        cardId: String,
        mutationId: String,
        attemptCount: Int = 0,
        in container: ModelContainer
    ) throws {
        let context = ModelContext(container)
        let mutation = try PendingMutation.make(
            mutationId: mutationId,
            userId: "account-a",
            kind: .reviewGrade,
            payload: ReviewGradePayload(cardId: cardId, rating: 3)
        )
        mutation.attemptCount = attemptCount
        context.insert(mutation)
        try context.save()
    }

    private func outcomeRecord(
        cardId: String,
        in container: ModelContainer
    ) -> MutationOutcomeRecord? {
        MutationOutcomeLedger.record(
            for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: cardId
            ),
            in: ModelContext(container)
        )
    }

    // MARK: An acknowledgement outlives the row it belonged to

    @Test("an applied grade leaves a durable applied record after its row is deleted")
    func appliedGradeIsRecorded() async throws {
        let container = try makeContainer()
        try insertGrade(cardId: "card-1", mutationId: "m-applied", in: container)
        let engine = SyncEngine(apiClient: GradeClient(), container: container)

        await engine.drainPendingWork(userId: "account-a")

        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.isEmpty)
        let record = try #require(outcomeRecord(cardId: "card-1", in: container))
        #expect(record.outcome == .applied)
        #expect(record.mutationId == "m-applied")
        #expect(record.wasApplied)
    }

    // MARK: A refusal is recorded as a refusal

    @Test("a structurally undispatchable grade is recorded as quarantined, never applied")
    func quarantinedGradeIsRecordedAsQuarantined() async throws {
        let container = try makeContainer()
        // A payload the dispatcher cannot decode: refused before transport.
        let context = ModelContext(container)
        context.insert(
            PendingMutation(
                mutationId: "m-malformed",
                userId: "account-a",
                kindRaw: MutationKind.reviewGrade.rawValue,
                payloadJSON: "{\"cardId\":\"card-2\"}"
            )
        )
        try context.save()
        let engine = SyncEngine(apiClient: GradeClient(), container: container)

        await engine.drainPendingWork(userId: "account-a")

        // A malformed payload has no subject to key on, so nothing is recorded —
        // and above all nothing is recorded as applied.
        #expect(outcomeRecord(cardId: "card-2", in: container)?.wasApplied != true)
        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.first?.status == .quarantined)
    }

    // MARK: The terminal ceiling is a settled outcome, and it is not success

    @Test("a grade that crosses the terminal retry ceiling is recorded as terminal")
    func terminalGradeIsRecordedAsTerminal() async throws {
        let container = try makeContainer()
        try insertGrade(
            cardId: "card-3", mutationId: "m-terminal", attemptCount: 7, in: container
        )
        let engine = SyncEngine(
            apiClient: GradeClient(error: .invalidInput("rating")), container: container
        )

        await engine.drainPendingWork(userId: "account-a")

        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.first?.status == .quarantined)
        let record = try #require(outcomeRecord(cardId: "card-3", in: container))
        #expect(record.outcome == .terminal)
        #expect(record.wasApplied == false)
        // Nothing may read a held grade as work the server took.
        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-a", kind: .reviewGrade, in: ModelContext(container)
        ).isEmpty)
    }

    // MARK: Still owed is the row's own business

    @Test("a retryable failure records nothing and leaves the row owed")
    func retryableFailureRecordsNothing() async throws {
        let container = try makeContainer()
        try insertGrade(cardId: "card-4", mutationId: "m-retry", in: container)
        let engine = SyncEngine(apiClient: GradeClient(error: .offline), container: container)

        await engine.drainPendingWork(userId: "account-a")

        #expect(outcomeRecord(cardId: "card-4", in: container) == nil)
        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.count == 1)
        #expect(rows.first?.status != .quarantined)
    }

    // MARK: Only kinds with a reader are recorded

    @Test("a kind no reader keys on records nothing when it applies")
    func kindWithoutASubjectRecordsNothing() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(
            try PendingMutation.make(
                mutationId: "m-cursor",
                userId: "account-a",
                kind: .progressCursor,
                payload: ProgressCursorPayload(bookId: "book-1", chapterId: "ch-1")
            )
        )
        try context.save()
        let engine = SyncEngine(apiClient: GradeClient(), container: container)

        await engine.drainPendingWork(userId: "account-a")

        #expect(try ModelContext(container)
            .fetch(FetchDescriptor<PendingMutation>()).isEmpty)
        #expect(MutationOutcomeLedger.records(
            userId: "account-a", kind: .progressCursor, in: ModelContext(container)
        ).isEmpty)
    }

    // MARK: Account scoping

    @Test("one account's acknowledgement is never readable as another's")
    func recordsAreAccountScoped() async throws {
        let container = try makeContainer()
        try insertGrade(cardId: "card-5", mutationId: "m-scoped", in: container)
        let engine = SyncEngine(apiClient: GradeClient(), container: container)

        await engine.drainPendingWork(userId: "account-a")

        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-a", kind: .reviewGrade, in: ModelContext(container)
        ) == ["card-5"])
        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-b", kind: .reviewGrade, in: ModelContext(container)
        ).isEmpty)
    }
}
