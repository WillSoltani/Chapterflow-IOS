import Foundation
import SwiftData
import Testing
@testable import Persistence

// MARK: - MutationOutcomeLedgerTests
//
// The ledger is the durable answer to "what did the server say about this work".
// It exists because the journal cannot answer it: a row is DELETED on
// acknowledgement and QUARANTINED on rejection, so a reader that infers the
// outcome from the row's absence reads a rejection as an acknowledgement — and
// learns nothing at all about a drain it did not observe.

@Suite("MutationOutcomeLedger", .serialized)
struct MutationOutcomeLedgerTests {

    private func freshContext() throws -> ModelContext {
        let schema = Schema([CachedKeyValue.self])
        let container = try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }

    // MARK: An acknowledgement is readable by someone who did not witness it

    @Test("an applied outcome staged by one reader is read back by another")
    func appliedOutcomeIsReadableLater() throws {
        let context = try freshContext()
        MutationOutcomeLedger.stage(
            .applied,
            mutationId: "m-1",
            for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-1"
            ),
            in: context
        )
        try context.save()

        // A different context over the same store: the record is durable, not a
        // fact one component happens to remember.
        let record = try #require(
            MutationOutcomeLedger.record(
                for: MutationOutcomeSubject(
                    userId: "account-a", kind: .reviewGrade, subjectId: "card-1"
                ),
                in: freshReader(context)
            )
        )
        #expect(record.outcome == .applied)
        #expect(record.mutationId == "m-1")
        #expect(record.wasApplied)
    }

    // MARK: A rejection is never readable as an acknowledgement

    @Test("a quarantined outcome is recorded as quarantined and never as applied")
    func quarantineIsNeverApplied() throws {
        let context = try freshContext()
        MutationOutcomeLedger.stage(
            .quarantined,
            mutationId: "m-2",
            for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-2"
            ),
            in: context
        )
        MutationOutcomeLedger.stage(
            .terminal,
            mutationId: "m-3",
            for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-3"
            ),
            in: context
        )
        try context.save()

        let applied = MutationOutcomeLedger.appliedSubjects(
            userId: "account-a", kind: .reviewGrade, in: context
        )
        #expect(applied.isEmpty)
        let records = MutationOutcomeLedger.records(
            userId: "account-a", kind: .reviewGrade, in: context
        )
        #expect(records["card-2"]?.outcome == .quarantined)
        #expect(records["card-3"]?.outcome == .terminal)
        #expect(records["card-2"]?.wasApplied == false)
        #expect(records["card-3"]?.wasApplied == false)
    }

    // MARK: Unsettled work is the journal's business, not the ledger's

    @Test("a retryable or auth-paused outcome records nothing")
    func unsettledOutcomesAreNotRecorded() throws {
        let context = try freshContext()
        MutationOutcomeLedger.stage(
            .retryable, mutationId: "m-4", for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-4"
            ), in: context
        )
        MutationOutcomeLedger.stage(
            .authPause, mutationId: "m-5", for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-5"
            ), in: context
        )
        try context.save()

        #expect(MutationOutcomeLedger.records(
            userId: "account-a", kind: .reviewGrade, in: context
        ).isEmpty)
    }

    // MARK: Account scoping

    @Test("one account never reads another account's outcomes")
    func outcomesAreAccountScoped() throws {
        let context = try freshContext()
        MutationOutcomeLedger.stage(
            .applied, mutationId: "m-6", for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-6"
            ), in: context
        )
        try context.save()

        #expect(MutationOutcomeLedger.record(
            for: MutationOutcomeSubject(
                userId: "account-b", kind: .reviewGrade, subjectId: "card-6"
            ),
            in: context
        ) == nil)
        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-b", kind: .reviewGrade, in: context
        ).isEmpty)
    }

    // MARK: Kind scoping

    @Test("one kind of work never reads another kind's outcomes")
    func outcomesAreKindScoped() throws {
        let context = try freshContext()
        MutationOutcomeLedger.stage(
            .applied, mutationId: "m-7", for: MutationOutcomeSubject(
                userId: "account-a", kind: .progressCursor, subjectId: "book-7"
            ), in: context
        )
        try context.save()

        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-a", kind: .reviewGrade, in: context
        ).isEmpty)
        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-a", kind: .progressCursor, in: context
        ) == ["book-7"])
    }

    // MARK: Supersession

    @Test("a later mutation for the same subject supersedes the earlier record")
    func laterMutationSupersedes() throws {
        let context = try freshContext()
        MutationOutcomeLedger.stage(
            .quarantined, mutationId: "m-8", for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-8"
            ), in: context
        )
        try context.save()
        MutationOutcomeLedger.stage(
            .applied, mutationId: "m-9", for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-8"
            ), in: context
        )
        try context.save()

        let record = try #require(MutationOutcomeLedger.record(
            for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-8"
            ),
            in: context
        ))
        #expect(record.outcome == .applied)
        #expect(record.mutationId == "m-9")
        #expect(try context.fetchCount(FetchDescriptor<CachedKeyValue>()) == 1)
    }

    // MARK: Consumption

    @Test("a consumed record is gone and the rest are untouched")
    func consumeRemovesOnlyTheNamedSubjects() throws {
        let context = try freshContext()
        for index in 1...3 {
            MutationOutcomeLedger.stage(
                .applied, mutationId: "m-\(index)", for: MutationOutcomeSubject(
                    userId: "account-a", kind: .reviewGrade, subjectId: "card-\(index)"
                ), in: context
            )
        }
        try context.save()

        MutationOutcomeLedger.stageConsume(
            userId: "account-a", kind: .reviewGrade, subjectIds: ["card-1", "card-3"], in: context
        )
        try context.save()

        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-a", kind: .reviewGrade, in: context
        ) == ["card-2"])
    }

    // MARK: Erasure

    @Test("account erasure removes that account's outcome records only")
    @MainActor
    func erasureRemovesOutcomeRecords() throws {
        let schema = Schema(PersistenceSchemaV8.models)
        let container = try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        MutationOutcomeLedger.stage(
            .applied, mutationId: "m-a", for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-1"
            ), in: context
        )
        MutationOutcomeLedger.stage(
            .applied, mutationId: "m-b", for: MutationOutcomeSubject(
                userId: "account-b", kind: .reviewGrade, subjectId: "card-1"
            ), in: context
        )
        context.insert(CachedKeyValue(key: "engagement.reviews.account-a", value: "{}"))
        try context.save()

        try UserDataWipe.wipe(userId: "account-a", context: context)

        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-a", kind: .reviewGrade, in: context
        ).isEmpty)
        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-b", kind: .reviewGrade, in: context
        ) == ["card-1"])
    }

    // MARK: Sign-out

    @Test("sign-out retains the outcome records that stand in for acknowledged work")
    @MainActor
    func signOutRetainsOutcomeRecords() throws {
        let schema = Schema(PersistenceSchemaV8.models)
        let container = try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        MutationOutcomeLedger.stage(
            .applied, mutationId: "m-a", for: MutationOutcomeSubject(
                userId: "account-a", kind: .reviewGrade, subjectId: "card-1"
            ), in: context
        )
        try context.save()

        _ = try UserDataWipe.wipeCacheRetainingUnsyncedWrites(
            userId: "account-a", context: context
        )

        #expect(MutationOutcomeLedger.appliedSubjects(
            userId: "account-a", kind: .reviewGrade, in: context
        ) == ["card-1"])
    }

    // MARK: Helpers

    /// A second context over the same store, so a read proves durability rather
    /// than the writer's own uncommitted state.
    private func freshReader(_ context: ModelContext) -> ModelContext {
        ModelContext(context.container)
    }
}
