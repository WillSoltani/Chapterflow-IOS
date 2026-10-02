import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import EngagementFeature

// MARK: - WP-REVIEW-01 durability suite
//
// A review grade is durable user work. Three things must hold the moment the
// user taps a grade button:
//
// 1. it survives the write that failed — offline, 5xx, decode failure, kill;
// 2. it does NOT move the card's schedule as though the server had agreed;
// 3. it is sent by exactly ONE dispatcher, so it is applied exactly once.
//
// The second is the quieter failure and the worse one: a card whose next-due
// date advanced locally disappears from the due count, so the reader is told
// "all caught up" about work the server never received.
//
// The third is why these tests drive the REAL `SyncEngine` rather than a
// stand-in: `PendingMutation` rows are dispatched by that engine and by nothing
// else, and a test double could drift from it silently.

@Suite("Review grade durability", .serialized)
struct ReviewGradeDurabilityTests {

    // MARK: 1 — a grade survives a failure that is not "offline"

    @Test("a grade is retained when the submit fails with a server error")
    func serverFailureRetainsTheGrade() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(
            gradeOutcome: .failure(.server(code: "boom", message: "", requestId: nil))
        )
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        _ = try await repo.fetchDueCards()

        _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)

        // The user graded the card. Nothing acknowledged it. It must still be
        // somewhere durable, not gone.
        let pending = await repo.pendingGradeCount()
        #expect(pending == 1)
    }

    // MARK: 2 — an unacknowledged grade never advances the schedule

    @Test("an unsynced grade does not advance the due count")
    func unsyncedGradeDoesNotAdvanceDueCount() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        let before = try await repo.fetchDueCards()
        #expect(before.dueCount == 1)

        _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: Date())

        // The server has not answered. The deck still owes this card, and the
        // count the hub renders must say so.
        let after = try await repo.fetchDueCards()
        #expect(after.dueCount == 1)
    }

    // MARK: 3 — pending is distinguishable from confirmed

    @Test("a pending grade is reported as pending, a confirmed one as confirmed")
    func pendingIsDistinguishableFromConfirmed() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let stack = makeReviewsStack(client: client, container: container, accountID: "account-a")
        let repo = stack.repository
        _ = try await repo.fetchDueCards()

        let pendingReceipt = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(pendingReceipt.durability == .pendingSync)
        let pendingDeck = try await repo.fetchDueCards()
        #expect(pendingDeck.pendingCardIDs.contains(sampleDueCard.cardId))
        #expect(pendingDeck.dueCards().isEmpty)

        await client.setGradeOutcome(.success)
        await repo.invalidate()
        // The queue is drained by the engine on its own trigger — reading the
        // deck is not one, because a pass costs every queued row an attempt.
        await stack.engine.drainPendingWork(userId: "account-a")
        let drained = try await repo.fetchDueCards(forceRefresh: true)
        #expect(drained.pendingCardIDs.isEmpty)
    }

    // MARK: 4 — relaunch

    @Test("a pending grade survives relaunch and resumes draining")
    func pendingGradeSurvivesRelaunch() async throws {
        let container = try makeReviewsContainer()
        let offlineClient = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        do {
            let repo = makeRepository(
                client: offlineClient, container: container, accountID: "account-a"
            )
            _ = try await repo.fetchDueCards()
            _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
            #expect(await repo.pendingGradeCount() == 1)
        }

        // Relaunch: a brand-new repository over the same durable store, and the
        // engine the session scope starts alongside it. `SyncEngine.start` takes
        // an eager pass exactly like this one, which is what resumes the queue —
        // the deck read no longer does, and must not.
        let onlineClient = ReviewsScriptedClient(gradeOutcome: .success)
        let relaunched = makeReviewsStack(
            client: onlineClient, container: container, accountID: "account-a"
        )
        #expect(await relaunched.repository.pendingGradeCount() == 1)
        _ = try await relaunched.repository.fetchDueCards()
        await relaunched.engine.drainPendingWork(userId: "account-a")
        #expect(await relaunched.repository.pendingGradeCount() == 0)
        #expect(await onlineClient.gradedCardIDs == [sampleDueCard.cardId])
    }

    // MARK: 5 — account isolation

    @Test("account B never drains account A's pending grade")
    func accountBNeverDrainsAccountAsGrade() async throws {
        let container = try makeReviewsContainer()
        let offlineClient = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let repoA = makeRepository(
            client: offlineClient, container: container, accountID: "account-a"
        )
        _ = try await repoA.fetchDueCards()
        _ = try? await repoA.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(await repoA.pendingGradeCount() == 1)

        // Account A signs out; account B signs in on the same device.
        let clientB = ReviewsScriptedClient(gradeOutcome: .success)
        let engineB = SyncEngine(apiClient: clientB, container: container)
        let repoB = ReviewsRepository(
            apiClient: clientB,
            modelContainer: container,
            accountID: "account-b",
            dispatchGrades: { await engineB.drainPendingWork(userId: "account-b") }
        )
        #expect(await repoB.pendingGradeCount() == 0)
        _ = try await repoB.fetchDueCards()
        // ...and the shared dispatcher, driven under B, leaves A's row alone.
        await engineB.drainPendingWork(userId: "account-b")
        #expect(await clientB.gradedCardIDs.isEmpty)

        // ...and when A returns, her queue is still hers.
        let clientA2 = ReviewsScriptedClient(gradeOutcome: .success)
        let repoA2 = makeRepository(
            client: clientA2, container: container, accountID: "account-a"
        )
        #expect(await repoA2.pendingGradeCount() == 1)
    }

    // MARK: 6 — sign-out

    @Test("a grade is never posted after the account's work permit is revoked")
    func noPostAfterSignOut() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let permit = SessionWorkPermit()
        let engine = SyncEngine(apiClient: client, container: container)
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a",
            workPermit: permit,
            dispatchGrades: { await engine.drainPendingWork(userId: "account-a") }
        )
        _ = try await repo.fetchDueCards()
        _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        await repo.waitForGradeHandOff()

        permit.invalidate()
        await client.setGradeOutcome(.success)

        // The account is gone. Nothing the reader's own session can still do —
        // another grade, a deck read, the pass either of them would start — may
        // put her grade on the wire under whoever signs in next.
        _ = try? await repo.gradeCard(dueCard(id: "card-2"), grade: .good, now: fixedNow)
        _ = try? await repo.fetchDueCards(forceRefresh: true)
        await repo.waitForGradeHandOff()
        #expect(await client.gradedCardIDs.isEmpty)
        // ...and her unsynced work is retained, not discarded with the session.
        #expect(await repo.pendingGradeCount() == 1)
    }

    // MARK: 7 — repeated action applies exactly once

    @Test("repeated grading of one card posts it exactly once")
    func repeatedGradingPostsOnce() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .success)
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        _ = try await repo.fetchDueCards()

        _ = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        // The card is no longer due; a repeat tap must not re-post it.
        _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        // The hand-off no longer runs on the reader's time, so the assertions
        // below wait for the pass the taps started rather than for the taps.
        await repo.waitForGradeHandOff()

        #expect(await client.gradedCardIDs == [sampleDueCard.cardId])
        #expect(await repo.pendingGradeCount() == 0)
    }

    // MARK: 8 — every retry reuses one idempotency key

    @Test("every retry of one grade carries the same idempotency key")
    func retriesReuseOneIdempotencyKey() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let stack = makeReviewsStack(client: client, container: container, accountID: "account-a")
        _ = try await stack.repository.fetchDueCards()
        _ = try? await stack.repository.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        await stack.repository.waitForGradeHandOff()

        // Two more passes on the engine's own triggers — reconnect, then
        // foreground — each of which must reuse the id minted with the row.
        await client.setGradeOutcome(.failure(.server(code: "x", message: "", requestId: nil)))
        await stack.engine.drainPendingWork(userId: "account-a")
        await client.setGradeOutcome(.success)
        await stack.engine.drainPendingWork(userId: "account-a")

        let keys = await client.idempotencyKeys
        #expect(keys.count >= 2)
        #expect(Set(keys).count == 1)
        #expect(keys.first?.isEmpty == false)
    }

    // MARK: 9 — an unattributable legacy row is held, never replayed

    @Test("a legacy unattributed outbox row is neither replayed nor deleted")
    func legacyRowIsHeldNotReplayed() async throws {
        let container = try makeReviewsContainer()
        let context = ModelContext(container)
        context.insert(
            PendingReviewGrade(
                cardId: "legacy-card",
                rating: 3,
                reviewedAt: "2001-01-01T00:00:00.000Z",
                optimisticStability: 1,
                optimisticDifficulty: 1,
                optimisticDueAt: "2001-01-08T00:00:00.000Z"
            )
        )
        try context.save()

        let client = ReviewsScriptedClient(gradeOutcome: .success)
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        let deck = try await repo.fetchDueCards()

        #expect(await client.gradedCardIDs.isEmpty)
        // Held is not enough: the count has to reach a surface a person can see,
        // so it travels with the deck to the model and the hub.
        #expect(deck.legacyHeldGradeCount == 1)
        let remaining = try ModelContext(container)
            .fetchCount(FetchDescriptor<PendingReviewGrade>())
        #expect(remaining == 1)
    }

    // MARK: 10 — the journal row is what SyncEngine dispatches

    @Test("a journaled grade carries exactly the shared reviewGrade contract")
    func journalRowMatchesSharedMutationContract() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        _ = try await repo.fetchDueCards()
        _ = try? await repo.gradeCard(sampleDueCard, grade: .hard, now: fixedNow)

        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.userId == "account-a")
        #expect(row.kind == .reviewGrade)
        // The one dispatcher has already tried this row and could not reach the
        // server, so it is `failed` rather than untouched. What must hold is that
        // it is RETAINED and still drainable: `failed` rows are refetched by the
        // next pass, and only quarantine stops the retrying.
        #expect(row.status != .quarantined)
        #expect(await repo.pendingGradeCount() == 1)

        // The stored blob must be exactly SyncEngine's `ReviewGradePayload`
        // shape, or the shared dispatcher quarantines it as malformed.
        let object = try JSONSerialization.jsonObject(with: Data(row.payloadJSON.utf8))
        let keys = Set((object as? [String: Any])?.keys ?? [:].keys)
        #expect(keys == ["cardId", "rating"])
    }

    // MARK: 11 — the cached deck is account-scoped

    @Test("account B offline never sees account A's cached deck")
    func cachedDeckIsNotReadableByAnotherAccount() async throws {
        let container = try makeReviewsContainer()
        let onlineClient = ReviewsScriptedClient(gradeOutcome: .success)
        let repoA = makeRepository(
            client: onlineClient, container: container, accountID: "account-a"
        )
        #expect(try await repoA.fetchDueCards().cards.count == 1)

        let offlineForB = ReviewsOfflineDeckClient()
        let repoB = ReviewsRepository(
            apiClient: offlineForB,
            modelContainer: container,
            accountID: "account-b"
        )
        do {
            _ = try await repoB.fetchDueCards()
            Issue.record("Account B must not be served account A's cached deck")
        } catch AppError.offline {
            // Expected: unknown, not another reader's deck.
        }
    }

    // MARK: 12 — the feature is not a second dispatcher

    @Test("the reviews repository never dispatches a journaled grade itself")
    func repositoryNeverDispatchesAJournaledGrade() async throws {
        let container = try makeReviewsContainer()
        // A row already in the shared journal, exactly as a relaunch finds one.
        let context = ModelContext(container)
        context.insert(
            try PendingMutation.make(
                mutationId: "review-grade.account-a.card-1.instance-a.1",
                userId: "account-a",
                kind: .reviewGrade,
                payload: ReviewGradeJournalPayload(cardId: "card-1", rating: 3)
            )
        )
        try context.save()

        // No dispatcher composed. `PendingMutation` has exactly one — SyncEngine
        // — and this repository must never be a second: a POST from here would
        // race that engine and apply the grade twice.
        let client = ReviewsScriptedClient(gradeOutcome: .success)
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a"
        )
        _ = try await repo.fetchDueCards(forceRefresh: true)

        #expect(await client.gradedCardIDs.isEmpty)
        #expect(await repo.pendingGradeCount() == 1)
    }

    // MARK: 13 — exactly once with two callers racing the same row

    @Test("one grade is posted once when a background drain and a refresh overlap")
    func overlappingDrainAndRefreshPostOneGradeOnce() async throws {
        let container = try makeReviewsContainer()
        let context = ModelContext(container)
        context.insert(
            try PendingMutation.make(
                mutationId: "review-grade.account-a.card-1.instance-a.1",
                userId: "account-a",
                kind: .reviewGrade,
                payload: ReviewGradeJournalPayload(cardId: "card-1", rating: 3)
            )
        )
        try context.save()

        // The grade POST is deliberately slow so the second caller arrives while
        // the first request is still on the wire — the exact window in which a
        // second drainer would send the same row again.
        let client = ReviewsScriptedClient(gradeOutcome: .success, gradeDelay: .milliseconds(150))
        let stack = makeReviewsStack(client: client, container: container, accountID: "account-a")

        // A background drain and the reader grading her next card, overlapping.
        // The tap is the repository's only remaining hand-off trigger, so it is
        // the one that can still race the engine's own passes.
        async let background: Void = stack.engine.drainPendingWork(userId: "account-a")
        _ = try await stack.repository.gradeCard(dueCard(id: "card-2"), grade: .good, now: fixedNow)
        await background
        await stack.repository.waitForGradeHandOff()

        // The seeded row is posted exactly once despite two live drainers.
        #expect(await client.gradedCardIDs.sorted() == [sampleDueCard.cardId, "card-2"])
        #expect(await stack.repository.pendingGradeCount() == 0)
    }

    // MARK: 14 — an applied grade is not re-offered from a stale cached deck

    @Test("a card the server already graded is not re-offered from the cached deck")
    func appliedGradeIsNotReOfferedFromCachedDeck() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .success)
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        _ = try await repo.fetchDueCards()

        // At the moment of the tap the grade is durable and unacknowledged, and
        // the receipt says exactly that. It is never reported as confirmed on
        // the strength of a request that has not come back.
        let receipt = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(receipt.durability == .pendingSync)

        await repo.waitForGradeHandOff()
        // Now the dispatcher has applied it. A repeat tap is answered from that
        // knowledge — confirmed, and carrying no card, because the dispatcher
        // discards the server's answer and the new schedule is unknown here.
        let repeatTap = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(repeatTap.durability == .confirmed)
        #expect(repeatTap.card == nil)

        // Now the deck cannot be re-read. The cached copy still lists the card as
        // due, but the server has already recorded an answer for it: asking it
        // again would grade it twice.
        await client.setDeckReachable(false)
        let deck = try await repo.fetchDueCards()
        #expect(deck.isFromCache)
        #expect(deck.dueCards().isEmpty)
        // ...and it is not claimed as owed to the server either.
        #expect(deck.pendingCardIDs.isEmpty)
        #expect(await client.gradedCardIDs == [sampleDueCard.cardId])
    }

    // MARK: 15 — an offline session does not spend the terminal retry budget

    @Test("an offline review session quarantines nothing and never blocks the reader")
    func offlineSessionSpendsNoRetryBudget() async throws {
        let container = try makeReviewsContainer()
        // Unrelated durable work already queued for this account: a reading
        // cursor from earlier. A drain pass spends an attempt on this row too.
        let context = ModelContext(container)
        context.insert(
            try PendingMutation.make(
                mutationId: "cursor-1",
                userId: "account-a",
                kind: .progressCursor,
                payload: ReviewsCursorPayload(bookId: "book-9", chapterId: "ch-9-2")
            )
        )
        try context.save()

        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let engine = SyncEngine(apiClient: client, container: container)
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a",
            dispatchGrades: { await engine.drainPendingWork(userId: "account-a") },
            isConnected: { false }
        )
        _ = try await repo.fetchDueCards()

        // The reader works through an eight-card deck with no connection — the
        // routine case for spaced repetition.
        let start = ContinuousClock.now
        for index in 1...8 {
            _ = try? await repo.gradeCard(dueCard(id: "card-\(index)"), grade: .good, now: fixedNow)
        }
        let elapsed = ContinuousClock.now - start
        await repo.waitForGradeHandOff()

        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        // Every grade is durable...
        #expect(rows.filter { $0.kind == .reviewGrade }.count == 8)
        // ...none of them is quarantined, which is terminal and has no way back...
        #expect(rows.allSatisfy { $0.status != .quarantined })
        // ...the queued reading cursor was not touched at all...
        #expect(rows.first { $0.mutationId == "cursor-1" }?.attemptCount == 0)
        #expect(await repo.pendingGradeCount() == 8)
        #expect(await repo.heldGradeCount() == 0)
        // ...and nothing was sent, because nothing could be.
        #expect(await client.gradedCardIDs.isEmpty)
        // A grade tap costs a disk write, not an outbox drain: this loop used to
        // take ~1.5 s per queued row per tap and grow with the deck.
        #expect(elapsed < .seconds(2))
    }

    // MARK: 16 — a failing hand-off does not restart on every tap

    @Test("a hand-off that cannot clear the queue is not restarted by every later grade")
    func stalledHandOffIsNotRestartedPerTap() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(
            gradeOutcome: .failure(.server(code: "boom", message: "", requestId: nil))
        )
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        _ = try await repo.fetchDueCards()

        for index in 1...8 {
            _ = try? await repo.gradeCard(dueCard(id: "card-\(index)"), grade: .good, now: fixedNow)
            await repo.waitForGradeHandOff()
        }

        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.count == 8)
        #expect(rows.allSatisfy { $0.status != .quarantined })
        // The first grade was tried once and then left to the engine's own
        // reconnect/foreground triggers. Eight taps must not cost it eight of
        // its eight attempts.
        let first = try #require(rows.sorted { $0.createdAt < $1.createdAt }.first)
        #expect(first.attemptCount <= 1)
    }

    // MARK: 17 — a confirmed grade survives relaunch

    @Test("a grade the server applied is not re-offered after a relaunch")
    func confirmedGradeSurvivesRelaunch() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .success)
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        _ = try await repo.fetchDueCards()
        _ = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        await repo.waitForGradeHandOff()
        #expect(await client.gradedCardIDs == [sampleDueCard.cardId])

        // The reader swipes the app away before the deck is re-read, and comes
        // back with no connection. The journal row is gone (the server has it)
        // and the cached deck predates the grade, so the only thing that can
        // stop the card being asked again is a record that survived the kill.
        let offlineClient = ReviewsScriptedClient(gradeOutcome: .success)
        await offlineClient.setDeckReachable(false)
        let relaunched = makeRepository(
            client: offlineClient, container: container, accountID: "account-a"
        )
        let deck = try await relaunched.fetchDueCards()

        #expect(deck.isFromCache)
        #expect(deck.dueCards().isEmpty)
        #expect(deck.awaitingScheduleCardIDs.contains(sampleDueCard.cardId))
        // ...and it is not claimed as owed to the server either.
        #expect(deck.pendingCardIDs.isEmpty)
    }

    // MARK: 18 — a deck read that predates a grade cannot answer for it

    @Test("a deck response computed before a grade does not clear that grade's marker")
    func inFlightDeckReadKeepsTheConfirmedMarker() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .success, deckDelay: .milliseconds(300))
        let repo = makeRepository(client: client, container: container, accountID: "account-a")
        _ = try await repo.fetchDueCards()

        // A slow pull-to-refresh is on the wire when the reader grades a card.
        // The response was computed server-side before the grade landed, so it
        // still lists the card as due — it cannot account for it.
        async let refresh: ReviewsDeck = repo.fetchDueCards(forceRefresh: true)
        // Proven on the wire, not guessed at with a sleep: the grade must land
        // while the request the server has already answered is still open.
        await waitForDeckRequests(client, atLeast: 2)
        _ = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        await repo.waitForGradeHandOff()
        _ = try await refresh

        let deck = try await repo.fetchDueCards()
        #expect(deck.awaitingScheduleCardIDs.contains(sampleDueCard.cardId))
        #expect(deck.dueCards().isEmpty)
        #expect(await client.gradedCardIDs == [sampleDueCard.cardId])
    }

    // MARK: 19 — FSRS: no client-side schedule (CR1-thin-feature-correctness-13)

    @Test("grading a card without server stability never traps")
    func gradingACardWithoutServerStabilityNeverTraps() async throws {
        // A due card with no `stability`, `difficulty` or `lastReviewAt` — the
        // deck route spreads whatever the row holds (`me/reviews/route.ts:85-91`).
        let json = #"{"cardId":"c","bookId":"b","front":"Q","back":"A","state":"review","dueAt":"2020-01-01T00:00:00.000Z"}"#
        let bare = try JSONCoding.decoder.decode(FsrsCard.self, from: Data(json.utf8))
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let repo = makeRepository(client: client, container: try makeReviewsContainer(), accountID: "account-a")
        let bareReceipt = try await repo.gradeCard(bare, grade: .good, now: fixedNow)
        let fullReceipt = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(bareReceipt.durability == fullReceipt.durability)
        #expect(bareReceipt.durability == .pendingSync)
    }

    @Test("a pending receipt carries no invented schedule")
    func aPendingReceiptCarriesNoInventedSchedule() async throws {
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let repo = makeRepository(client: client, container: try makeReviewsContainer(), accountID: "account-a")
        _ = try await repo.fetchDueCards()
        let first = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        // The repeat tap takes the already-queued path.
        let repeated = try await repo.gradeCard(sampleDueCard, grade: .easy, now: fixedNow)
        for receipt in [first, repeated] {
            #expect(receipt.durability == .pendingSync)
            #expect(receipt.card == nil)
        }
    }
}
