import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import EngagementFeature

// MARK: - WP-REVIEW-01 round 3: acknowledgement, not inference
//
// These three tests exist because this repository used to learn what the server
// said by DIFFING THE JOURNAL: it noted which rows were owed, asked the
// dispatcher to take a pass, and treated every row that had left the pending set
// as applied. Three failures came out of that one mistake:
//
//   1. a row also leaves the pending set when it is QUARANTINED, so a rejected
//      grade was written down as confirmed;
//   2. the diff only exists for a pass this repository itself triggered, so a
//      drain started by reachability left no record and the card was graded
//      twice;
//   3. and to have a diff at all, every deck read had to trigger a pass — which
//      spends one of the engine's eight terminal attempts on EVERY queued row on
//      the device, the reader's notes and reading cursors included.
//
// The fix is that the dispatcher records what the server said (see
// `MutationOutcomeLedger`), so there is nothing left to infer.

@Suite("Review grade acknowledgement", .serialized)
struct ReviewGradeAcknowledgementTests {

    // MARK: 1 — a quarantined grade is never recorded or rendered as applied

    @Test("a grade the dispatcher quarantined is held, never recorded as applied")
    func quarantinedGradeIsNeverRecordedAsApplied() async throws {
        let container = try makeReviewsContainer()
        // A refusal no retry can change.
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.invalidInput("rating")))
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        _ = try await repo.fetchDueCards()

        // card-1's grade has been failing for days and is one attempt from the
        // terminal ceiling: the next pass quarantines it. Quarantine has no way
        // back, so this is the grade that must NEVER read as work the server took.
        let context = ModelContext(container)
        let doomed = try PendingMutation.make(
            mutationId: "review-grade.account-a.card-1.instance-a.1",
            userId: "account-a",
            kind: .reviewGrade,
            payload: ReviewGradeJournalPayload(cardId: "card-1", rating: 3)
        )
        doomed.attemptCount = 7
        context.insert(doomed)
        try context.save()

        // The reader grades a different card. That tap hands the queue over, and
        // the pass it starts is what pushes card-1 across the ceiling.
        _ = try await repo.gradeCard(dueCard(id: "card-2"), grade: .good, now: fixedNow)
        await repo.waitForGradeHandOff()
        #expect(await repo.heldGradeCount() == 1)

        // card-1 was REFUSED. Answering it again must queue a fresh grade, not be
        // waved through as something the server already has.
        let retry = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(retry.durability == .pendingSync)

        // ...and the deck says the same thing: held, still offered, never awaiting
        // a schedule the server never wrote.
        await client.setDeckReachable(false)
        let deck = try await repo.fetchDueCards(forceRefresh: true)
        #expect(deck.awaitingScheduleCardIDs.isEmpty)
        #expect(deck.heldCardIDs.contains("card-1"))
        #expect(await client.gradedCardIDs.isEmpty)
    }

    // MARK: 2 — an unwitnessed drain leaves the same record a witnessed one does

    @Test("a grade acknowledged by a drain this repository never saw is applied exactly once")
    func unwitnessedDrainAppliesTheGradeExactlyOnce() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .success)
        let engine = SyncEngine(apiClient: client, container: container)
        // Offline at the tap: this repository hands nothing off and observes no
        // pass. The engine's own path monitor is what drains the row.
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a",
            dispatchGrades: { await engine.drainPendingWork(userId: "account-a") },
            isConnected: { false }
        )
        _ = try await repo.fetchDueCards()
        _ = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(await repo.pendingGradeCount() == 1)

        // Reachability returns and the engine drains on its own trigger.
        await engine.drainPendingWork(userId: "account-a")
        #expect(await client.gradedCardIDs == [sampleDueCard.cardId])

        // The reader answers the same card again — the app was never told the
        // first answer landed, and the journal row that would have said so is gone.
        let repeatTap = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(repeatTap.durability == .confirmed)
        #expect(repeatTap.card == nil)
        #expect(await repo.pendingGradeCount() == 0)

        // A second pass must not re-apply it: one intended review, one FSRS advance.
        await engine.drainPendingWork(userId: "account-a")
        #expect(await client.gradedCardIDs == [sampleDueCard.cardId])

        // ...and the cached deck does not offer the card again either.
        await client.setDeckReachable(false)
        let deck = try await repo.fetchDueCards(forceRefresh: true)
        #expect(deck.awaitingScheduleCardIDs.contains(sampleDueCard.cardId))
        #expect(deck.pendingCardIDs.isEmpty)
        #expect(deck.dueCards().isEmpty)
    }

    // MARK: 3 — reading the deck costs the queue nothing

    @Test("opening the deck spends no retry attempt on unrelated queued work")
    func deckReadSpendsNoRetryAttempt() async throws {
        let container = try makeReviewsContainer()
        let context = ModelContext(container)
        // The reader's own queued work from earlier in the day: a reading cursor.
        // A drain pass spends one of its eight terminal attempts on this row.
        context.insert(
            try PendingMutation.make(
                mutationId: "cursor-1",
                userId: "account-a",
                kind: .progressCursor,
                payload: ReviewsCursorPayload(bookId: "book-9", chapterId: "ch-9-2")
            )
        )
        // ...and an owed review grade, which is what used to make the deck read
        // take a pass over EVERYTHING.
        context.insert(
            try PendingMutation.make(
                mutationId: "review-grade.account-a.card-1.instance-a.1",
                userId: "account-a",
                kind: .reviewGrade,
                payload: ReviewGradeJournalPayload(cardId: "card-1", rating: 3)
            )
        )
        try context.save()

        let client = ReviewsScriptedClient(gradeOutcome: .failure(.invalidInput("rating")))
        let repo = makeRepository(client: client, container: container, accountID: "account-a")

        // Opening the hub, then pulling to refresh, then finishing a session.
        _ = try await repo.fetchDueCards()
        _ = try await repo.fetchDueCards(forceRefresh: true)
        _ = try await repo.fetchDueCards(forceRefresh: true)
        await repo.waitForGradeHandOff()

        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.first { $0.mutationId == "cursor-1" }?.attemptCount == 0)
        #expect(rows.first { $0.kind == .reviewGrade }?.attemptCount == 0)
        #expect(rows.allSatisfy { $0.status != .quarantined })
        #expect(await client.gradedCardIDs.isEmpty)
        // Nothing was lost by not draining: the grade is still owed and still says so.
        #expect(await repo.pendingGradeCount() == 1)
    }
}
