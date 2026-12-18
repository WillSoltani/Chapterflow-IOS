import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import EngagementFeature

// MARK: - WP-REVIEW-01 durability fixtures
//
// Shared by the durability suite. `internal` rather than `private` only so the
// suite can live in a file of readable length; nothing here is production code.

// MARK: - Fixtures

let fixedNow = Date(timeIntervalSinceReferenceDate: 0)

/// The shape `SyncEngine` expects for a queued reading cursor — used only to
/// put unrelated durable work in the same account's outbox.
///
/// It must match `SyncEngine.ProgressCursorPayload` EXACTLY. A row the dispatcher
/// cannot decode is quarantined before transport without ever spending an
/// attempt, which would quietly make "this row was not retried" true for the
/// wrong reason and let a test that guards the reader's retry budget pass while
/// the budget was in fact being spent.
struct ReviewsCursorPayload: Codable, Sendable {
    let bookId: String
    let chapterId: String
}

func dueCard(id: String) -> FsrsCard {
    FsrsCard(
        cardId: id,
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
}

let sampleDueCard = FsrsCard(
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

/// The production wiring: this repository journals a grade, and `SyncEngine` —
/// the app's only `PendingMutation` dispatcher — sends it.
func makeRepository(
    client: ReviewsScriptedClient,
    container: ModelContainer,
    accountID: String
) -> ReviewsRepository {
    let engine = SyncEngine(apiClient: client, container: container)
    return ReviewsRepository(
        apiClient: client,
        modelContainer: container,
        accountID: accountID,
        dispatchGrades: { await engine.drainPendingWork(userId: accountID) }
    )
}

/// The same wiring, with the engine handed back.
///
/// A test needs it whenever the drain it wants is the one the app takes on its
/// own — reconnect, foreground, background refresh — rather than one this
/// repository asked for. That distinction is the whole point of the
/// acknowledgement ledger, so it has to be expressible here.
func makeReviewsStack(
    client: some APIClientProtocol,
    container: ModelContainer,
    accountID: String,
    isConnected: @escaping @Sendable () -> Bool = { true }
) -> (repository: ReviewsRepository, engine: SyncEngine) {
    let engine = SyncEngine(apiClient: client, container: container)
    let repository = ReviewsRepository(
        apiClient: client,
        modelContainer: container,
        accountID: accountID,
        dispatchGrades: { await engine.drainPendingWork(userId: accountID) },
        isConnected: isConnected
    )
    return (repository, engine)
}

func makeReviewsContainer() throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}

let reviewsDeckJSON = """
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

let gradedCardJSON = """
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
struct ReviewsOfflineDeckClient: APIClientProtocol {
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
actor ReviewsScriptedClient: APIClientProtocol {

    private var gradeOutcome: ReviewGradeOutcome
    private var deckReachable = true
    let gradeDelay: Duration?
    let deckDelay: Duration?
    private(set) var gradedCardIDs: [String] = []
    private(set) var idempotencyKeys: [String] = []
    /// Deck requests that have been ACCEPTED — counted before the delay, so a
    /// test can prove a slow GET is already on the wire rather than guessing
    /// with a sleep.
    private(set) var deckRequestCount = 0

    init(
        gradeOutcome: ReviewGradeOutcome,
        gradeDelay: Duration? = nil,
        deckDelay: Duration? = nil
    ) {
        self.gradeOutcome = gradeOutcome
        self.gradeDelay = gradeDelay
        self.deckDelay = deckDelay
    }

    func setGradeOutcome(_ outcome: ReviewGradeOutcome) {
        gradeOutcome = outcome
    }

    /// Whether `GET /book/me/reviews` can be served at all.
    func setDeckReachable(_ reachable: Bool) {
        deckReachable = reachable
    }

    nonisolated func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try await handle(endpoint)
    }

    func handle<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if endpoint.path == "/book/me/reviews" {
            deckRequestCount += 1
            // A bounded delay only — never a gate that could wedge the suite.
            if let deckDelay {
                try? await Task.sleep(for: deckDelay)
            }
            guard deckReachable else { throw AppError.offline }
            return try JSONCoding.decoder.decode(T.self, from: Data(reviewsDeckJSON.utf8))
        }
        guard endpoint.path.hasPrefix("/book/me/reviews/") else { throw AppError.notFound }
        let cardID = String(endpoint.path.dropFirst("/book/me/reviews/".count))
        idempotencyKeys.append(endpoint.idempotencyKey ?? "")
        // A bounded delay only — never a gate that could wedge the suite.
        if let gradeDelay {
            try? await Task.sleep(for: gradeDelay)
        }
        switch gradeOutcome {
        case .failure(let error):
            throw error
        case .success:
            gradedCardIDs.append(cardID)
            return try JSONCoding.decoder.decode(T.self, from: Data(gradedCardJSON.utf8))
        }
    }
}

// MARK: - Bounded waits

/// Waits until the client has accepted `count` deck requests.
///
/// Bounded by a deadline that RECORDS A FAILURE rather than hanging: an
/// unbounded gate would wedge the whole parallel suite silently. The deadline is
/// generous because a loaded CI runner can stall the suite for seconds; a satisfied
/// wait returns at once.
func waitForDeckRequests(
    _ client: ReviewsScriptedClient,
    atLeast count: Int,
    timeout: Duration = .seconds(20),
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await client.deckRequestCount >= count { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("Timed out waiting for \(count) deck request(s)", sourceLocation: sourceLocation)
}
