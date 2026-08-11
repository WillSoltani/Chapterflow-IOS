import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import EngagementFeature

// MARK: - WP-REVIEW-01 durability suite
//
// A review grade is durable user work. Two things must hold the moment the user
// taps a grade button:
//
// 1. it survives the write that failed — offline, 5xx, decode failure, kill;
// 2. it does NOT move the card's schedule as though the server had agreed.
//
// The second is the quieter failure and the worse one: a card whose next-due
// date advanced locally disappears from the due count, so the reader is told
// "all caught up" about work the server never received.

@Suite("Review grade durability", .serialized)
struct ReviewGradeDurabilityTests {

    // MARK: 1 — a grade survives a failure that is not "offline"

    @Test("a grade is retained when the submit fails with a server error")
    func serverFailureRetainsTheGrade() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(
            gradeOutcome: .failure(.server(code: "boom", message: "", requestId: nil))
        )
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a"
        )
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
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a"
        )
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
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a"
        )
        _ = try await repo.fetchDueCards()

        let pendingReceipt = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(pendingReceipt.durability == .pendingSync)
        let pendingDeck = try await repo.fetchDueCards()
        #expect(pendingDeck.pendingCardIDs.contains(sampleDueCard.cardId))
        #expect(pendingDeck.dueCards().isEmpty)

        await client.setGradeOutcome(.success)
        await repo.invalidate()
        let drained = try await repo.fetchDueCards(forceRefresh: true)
        #expect(drained.pendingCardIDs.isEmpty)
    }

    // MARK: 4 — relaunch

    @Test("a pending grade survives relaunch and resumes draining")
    func pendingGradeSurvivesRelaunch() async throws {
        let container = try makeReviewsContainer()
        let offlineClient = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        do {
            let repo = ReviewsRepository(
                apiClient: offlineClient,
                modelContainer: container,
                accountID: "account-a"
            )
            _ = try await repo.fetchDueCards()
            _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
            #expect(await repo.pendingGradeCount() == 1)
        }

        // Relaunch: a brand-new repository over the same durable store.
        let onlineClient = ReviewsScriptedClient(gradeOutcome: .success)
        let relaunched = ReviewsRepository(
            apiClient: onlineClient,
            modelContainer: container,
            accountID: "account-a"
        )
        #expect(await relaunched.pendingGradeCount() == 1)
        _ = try await relaunched.fetchDueCards()
        #expect(await relaunched.pendingGradeCount() == 0)
        #expect(await onlineClient.gradedCardIDs == [sampleDueCard.cardId])
    }

    // MARK: 5 — account isolation

    @Test("account B never drains account A's pending grade")
    func accountBNeverDrainsAccountAsGrade() async throws {
        let container = try makeReviewsContainer()
        let offlineClient = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let repoA = ReviewsRepository(
            apiClient: offlineClient,
            modelContainer: container,
            accountID: "account-a"
        )
        _ = try await repoA.fetchDueCards()
        _ = try? await repoA.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        #expect(await repoA.pendingGradeCount() == 1)

        // Account A signs out; account B signs in on the same device.
        let clientB = ReviewsScriptedClient(gradeOutcome: .success)
        let repoB = ReviewsRepository(
            apiClient: clientB,
            modelContainer: container,
            accountID: "account-b"
        )
        #expect(await repoB.pendingGradeCount() == 0)
        _ = try await repoB.fetchDueCards()
        #expect(await clientB.gradedCardIDs.isEmpty)

        // ...and when A returns, her queue is still hers.
        let clientA2 = ReviewsScriptedClient(gradeOutcome: .success)
        let repoA2 = ReviewsRepository(
            apiClient: clientA2,
            modelContainer: container,
            accountID: "account-a"
        )
        #expect(await repoA2.pendingGradeCount() == 1)
    }

    // MARK: 6 — sign-out

    @Test("a grade is never posted after the account's work permit is revoked")
    func noPostAfterSignOut() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let permit = SessionWorkPermit()
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a",
            workPermit: permit
        )
        _ = try await repo.fetchDueCards()
        _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)

        permit.invalidate()
        await client.setGradeOutcome(.success)
        _ = try? await repo.fetchDueCards(forceRefresh: true)
        #expect(await client.gradedCardIDs.isEmpty)
    }

    // MARK: 7 — repeated action applies exactly once

    @Test("repeated grading of one card posts it exactly once")
    func repeatedGradingPostsOnce() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .success)
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a"
        )
        _ = try await repo.fetchDueCards()

        _ = try await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)
        // The card is no longer due; a repeat tap must not re-post it.
        _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)

        #expect(await client.gradedCardIDs == [sampleDueCard.cardId])
        #expect(await repo.pendingGradeCount() == 0)
    }

    // MARK: 8 — every retry reuses one idempotency key

    @Test("every retry of one grade carries the same idempotency key")
    func retriesReuseOneIdempotencyKey() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a"
        )
        _ = try await repo.fetchDueCards()
        _ = try? await repo.gradeCard(sampleDueCard, grade: .good, now: fixedNow)

        await client.setGradeOutcome(.failure(.server(code: "x", message: "", requestId: nil)))
        _ = try? await repo.fetchDueCards(forceRefresh: true)
        await client.setGradeOutcome(.success)
        _ = try? await repo.fetchDueCards(forceRefresh: true)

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
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a"
        )
        _ = try await repo.fetchDueCards()

        #expect(await client.gradedCardIDs.isEmpty)
        #expect(await repo.heldLegacyGradeCount() == 1)
        let remaining = try ModelContext(container)
            .fetchCount(FetchDescriptor<PendingReviewGrade>())
        #expect(remaining == 1)
    }

    // MARK: 10 — the journal row is what SyncEngine dispatches

    @Test("a journaled grade carries exactly the shared reviewGrade contract")
    func journalRowMatchesSharedMutationContract() async throws {
        let container = try makeReviewsContainer()
        let client = ReviewsScriptedClient(gradeOutcome: .failure(.offline))
        let repo = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: "account-a"
        )
        _ = try await repo.fetchDueCards()
        _ = try? await repo.gradeCard(sampleDueCard, grade: .hard, now: fixedNow)

        let rows = try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.userId == "account-a")
        #expect(row.kind == .reviewGrade)
        #expect(row.status == .pending)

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
        let repoA = ReviewsRepository(
            apiClient: onlineClient,
            modelContainer: container,
            accountID: "account-a"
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
}

// MARK: - Fixtures

private let fixedNow = Date(timeIntervalSinceReferenceDate: 0)

private let sampleDueCard = FsrsCard(
    cardId: "card-1",
    bookId: "book-1",
    chapterId: "chapter-1",
    front: "What is FSRS?",
    back: "A spaced repetition scheduling algorithm.",
    dueAt: "2000-12-31T00:00:00Z",
    stability: 5.0,
    difficulty: 4.5,
    state: .due,
    lastReviewAt: "2000-12-27T00:00:00Z",
    reps: 2,
    lapses: 0,
    elapsedDays: 5.0,
    scheduledDays: 5,
    retrievability: 0.9
)

private func makeReviewsContainer() throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, configurations: configuration)
}

private let reviewsDeckJSON = """
{
    "cards": [{
        "cardId": "card-1",
        "bookId": "book-1",
        "chapterId": "chapter-1",
        "front": "What is FSRS?",
        "back": "A spaced repetition scheduling algorithm.",
        "dueAt": "2000-12-31T00:00:00Z",
        "stability": 5.0,
        "difficulty": 4.5,
        "state": "review",
        "lastReviewAt": "2000-12-27T00:00:00Z",
        "reps": 2,
        "lapses": 0,
        "elapsedDays": 5.0,
        "scheduledDays": 5,
        "retrievability": 0.9
    }],
    "count": 1
}
"""

private let gradedCardJSON = """
{
    "card": {
        "cardId": "card-1",
        "bookId": "book-1",
        "chapterId": "chapter-1",
        "front": "What is FSRS?",
        "back": "A spaced repetition scheduling algorithm.",
        "dueAt": "2099-01-31T00:00:00Z",
        "stability": 8.0,
        "difficulty": 4.9,
        "state": "review",
        "lastReviewAt": "2001-01-01T00:00:00Z",
        "reps": 3,
        "lapses": 0,
        "elapsedDays": 5.0,
        "scheduledDays": 30,
        "retrievability": 0.9
    }
}
"""

/// Every call fails offline, so the only deck a repository could show is a
/// cached one.
private struct ReviewsOfflineDeckClient: APIClientProtocol {
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw AppError.offline
    }
}

// MARK: - Scripted client

enum ReviewGradeOutcome: Sendable {
    case success
    case failure(AppError)
}

/// Serves the deck and lets the test script the grade outcome mid-flight,
/// recording every card id posted and every idempotency key sent.
private actor ReviewsScriptedClient: APIClientProtocol {

    private var gradeOutcome: ReviewGradeOutcome
    private(set) var gradedCardIDs: [String] = []
    private(set) var idempotencyKeys: [String] = []

    init(gradeOutcome: ReviewGradeOutcome) {
        self.gradeOutcome = gradeOutcome
    }

    func setGradeOutcome(_ outcome: ReviewGradeOutcome) {
        gradeOutcome = outcome
    }

    nonisolated func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try await handle(endpoint)
    }

    private func handle<T: Decodable & Sendable>(_ endpoint: Endpoint) throws -> T {
        if endpoint.path == "/book/me/reviews" {
            return try JSONCoding.decoder.decode(T.self, from: Data(reviewsDeckJSON.utf8))
        }
        guard endpoint.path.hasPrefix("/book/me/reviews/") else { throw AppError.notFound }
        let cardID = String(endpoint.path.dropFirst("/book/me/reviews/".count))
        idempotencyKeys.append(endpoint.idempotencyKey ?? "")
        switch gradeOutcome {
        case .failure(let error):
            throw error
        case .success:
            gradedCardIDs.append(cardID)
            return try JSONCoding.decoder.decode(T.self, from: Data(gradedCardJSON.utf8))
        }
    }
}
