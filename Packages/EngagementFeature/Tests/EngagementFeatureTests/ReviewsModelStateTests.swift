import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import EngagementFeature

// MARK: - WP-REVIEW-01 — the hub tells the truth about which state it is in
//
// "No cards due", "we could not load your cards" and "we do not know, you are
// offline" are three different facts. The model must not collapse them, or the
// screen cannot render them differently (DESIGN_LANGUAGE_SPEC §State treatments).

@Suite("Reviews model state", .serialized)
@MainActor
struct ReviewsModelStateTests {

    @Test("offline with nothing cached is offline, not empty and not an error")
    func offlineIsItsOwnState() async {
        let model = ReviewsModel(repository: makeRepository(deck: nil, gradeSucceeds: false))
        await model.refresh()
        guard case .offline = model.loadState else {
            Issue.record("Expected .offline, got \(model.loadState)")
            return
        }
    }

    @Test("a load failure is an error state, distinct from an empty deck")
    func loadFailureIsAnErrorState() async {
        let model = ReviewsModel(repository: makeFailingRepository())
        await model.refresh()
        guard case .error = model.loadState else {
            Issue.record("Expected .error, got \(model.loadState)")
            return
        }
    }

    @Test("a server-confirmed empty deck loads as zero due, not as an error")
    func emptyDeckIsLoadedNotError() async {
        let model = ReviewsModel(repository: makeRepository(deck: .empty, gradeSucceeds: true))
        await model.refresh()
        guard case .loaded(let dueCount, _, _) = model.loadState else {
            Issue.record("Expected .loaded, got \(model.loadState)")
            return
        }
        #expect(dueCount == 0)
    }

    @Test("a grade that could not be saved anywhere does not advance the session")
    func unsavableGradeDoesNotAdvance() async throws {
        // No durable store and a server that refuses: there is nowhere to put
        // the grade, so the card must stay put and the reader must be told.
        let repository = ReviewsRepository(apiClient: ReviewsStateClient(deck: .due, gradeSucceeds: false))
        let model = ReviewsModel(repository: repository)
        model.startSession()
        try await waitUntil("the session to start") { model.sessionState != .inactive }

        #expect(model.sessionState == .front)
        model.revealBack()
        model.grade(.good)
        try await waitUntil("the grade attempt to finish") { !model.isGrading }

        #expect(model.lastGradeWasNotSaved)
        #expect(model.sessionState == .back)
    }

    @Test("a durably queued grade advances the session and is counted as pending")
    func queuedGradeAdvancesAndIsCounted() async throws {
        let repository = makeRepository(deck: .due, gradeSucceeds: false)
        let model = ReviewsModel(repository: repository)
        model.startSession()
        try await waitUntil("the session to start") { model.sessionState != .inactive }
        #expect(model.sessionState == .front)

        model.revealBack()
        model.grade(.good)
        try await waitUntil("the grade attempt to finish") { !model.isGrading }

        #expect(!model.lastGradeWasNotSaved)
        #expect(model.pendingGradeCount == 1)
        if case .done = model.sessionState {} else {
            Issue.record("Expected the session to advance past the graded card")
        }
    }

    // MARK: - A failed refresh never erases a deck that is already on screen

    @Test("a refresh that fails leaves the loaded deck on screen")
    func failedRefreshKeepsTheLoadedDeck() async throws {
        let client = ReviewsFlakyDeckClient()
        let model = ReviewsModel(repository: ReviewsRepository(apiClient: client))
        await model.refresh()
        guard case .loaded(let dueCount, _, _) = model.loadState, dueCount == 1 else {
            Issue.record("Expected a loaded deck, got \(model.loadState)")
            return
        }

        await client.setDeckOutcome(.failure(.server(code: "boom", message: "", requestId: nil)))
        await model.refresh()

        // The hub said "1 card due today". A transient 500 must not turn that
        // into "we couldn't load your cards" — the deck is still known.
        guard case .loaded(let retained, _, _) = model.loadState else {
            Issue.record("A failed refresh erased the loaded deck: \(model.loadState)")
            return
        }
        #expect(retained == 1)
        #expect(model.refreshFailure != nil)
    }

    @Test("a refresh in flight never replaces the deck with skeletons")
    func refreshInFlightDoesNotShowSkeletons() async throws {
        let client = ReviewsFlakyDeckClient(deckDelay: .milliseconds(200))
        let model = ReviewsModel(repository: ReviewsRepository(apiClient: client))
        await model.refresh()
        #expect(!model.isLoading)

        let refreshing = Task { await model.refresh() }
        try await waitUntil("the refresh to start") { model.isRefreshing }
        #expect(!model.isLoading)
        guard case .loaded = model.loadState else {
            Issue.record("A refresh replaced the loaded deck: \(model.loadState)")
            return
        }
        await refreshing.value
    }

    @Test("a failed first load with nothing behind it still owns the screen")
    func failedFirstLoadIsAFullScreenError() async {
        let client = ReviewsFlakyDeckClient()
        await client.setDeckOutcome(.failure(.server(code: "boom", message: "", requestId: nil)))
        let model = ReviewsModel(repository: ReviewsRepository(apiClient: client))
        await model.refresh()

        guard case .error = model.loadState else {
            Issue.record("Expected .error, got \(model.loadState)")
            return
        }
        #expect(model.refreshFailure == nil)
    }

    // MARK: - A session that cannot start says so instead of reporting "done"

    @Test("a hub with due cards but nothing answerable offers no session to start")
    func startIsBlockedWhenEveryDueCardIsWaitingToSync() async throws {
        let schema = Schema(PersistenceSchemaV8.models)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelStoreOpener.open(for: schema, configurations: configuration)
        // The one due card has already been graded on this device and is waiting
        // to sync, so it is withheld from the session — while the server's due
        // count still counts it, because it is still owed.
        let context = ModelContext(container)
        context.insert(
            try PendingMutation.make(
                mutationId: "review-grade.account-a.card-1.instance.1",
                userId: "account-a",
                kind: .reviewGrade,
                payload: ReviewGradeJournalPayload(cardId: "card-1", rating: 3)
            )
        )
        try context.save()

        let repository = ReviewsRepository(
            apiClient: ReviewsStateClient(deck: .due, gradeSucceeds: true),
            modelContainer: container,
            accountID: "account-a"
        )
        let model = ReviewsModel(repository: repository)
        await model.refresh()

        guard case .loaded(let dueCount, _, _) = model.loadState else {
            Issue.record("Expected a loaded deck, got \(model.loadState)")
            return
        }
        // The count the hub renders is unchanged — it is the server's...
        #expect(dueCount == 1)
        #expect(model.pendingGradeCount == 1)
        // ...but there is nothing a session could ask, so the control that
        // starts one must not present itself as ready.
        #expect(model.reviewableCardCount == 0)

        model.startSession()
        try await waitUntil("the start attempt to resolve") { model.sessionUnavailable != nil }

        // Reporting a completed session of zero cards is a state the hub renders
        // as nothing at all — a tap the reader sees no answer to.
        #expect(model.sessionState == .inactive)
        #expect(model.sessionUnavailable == .gradesWaitingToSync(count: 1))
    }

    @Test("a hub with answerable cards still starts a session and clears the reason")
    func startIsOfferedWhenCardsAreAnswerable() async throws {
        let repository = makeRepository(deck: .due, gradeSucceeds: true)
        let model = ReviewsModel(repository: repository)
        await model.refresh()

        #expect(model.reviewableCardCount == 1)
        #expect(model.sessionUnavailable == nil)

        model.startSession()
        try await waitUntil("the session to start") { model.sessionState != .inactive }
        #expect(model.sessionState == .front)
        #expect(model.sessionUnavailable == nil)
    }

    // MARK: - DUETOTAL: a page is a floor until the server says it is all

    @Test("a full page with more due is a lower bound, shown and spoken as one")
    func aFullPageWithMoreDueIsALowerBound() async throws {
        // `me/reviews/route.ts:85-91`: twenty cards, `count` 20 (the page
        // length), and `hasMore: true` — the server has more due than it sent.
        let model = ReviewsModel(repository: ReviewsRepository(apiClient: ReviewsPageClient(page: .fullWithMore)))
        await model.refresh()
        guard case .loaded(let dueCount, _, let completeness) = model.loadState else {
            Issue.record("Expected a loaded deck, got \(model.loadState)")
            return
        }
        #expect(dueCount == 20)
        #expect(completeness == .lowerBound)
        #expect(spokenDueFigure(dueCount, completeness) == "At least 20 cards due today")
    }

    @Test(
        "the due figure is exact only when the read proves it complete",
        arguments: [
            (ReviewsPage.fullWithMore, ReviewsDueCompleteness.lowerBound),
            (.fullNoMore, .exact),
            (.fullUnsaid, .lowerBound),
            (.shortUnsaid, .exact),
        ]
    )
    func theFigureIsExactOnlyWhenProven(page: ReviewsPage, expected: ReviewsDueCompleteness) async {
        let model = ReviewsModel(repository: ReviewsRepository(apiClient: ReviewsPageClient(page: page)))
        await model.refresh()
        guard case .loaded(_, _, let completeness) = model.loadState else {
            Issue.record("Expected a loaded deck, got \(model.loadState)")
            return
        }
        #expect(completeness == expected)
    }

    @Test("an exact figure is spoken as the count alone")
    func anExactFigureIsSpokenAsTheCount() {
        #expect(spokenDueFigure(20, .exact) == "20 cards due today")
        #expect(spokenDueFigure(1, .exact) == "1 card due today")
    }

    @Test("finishing a page while the server reported more is not 'All caught up'")
    func finishingAPageWithMoreDueIsNotCaughtUp() async throws {
        let model = ReviewsModel(repository: makePagedRepository(page: .fullWithMore))
        model.startSession()
        try await waitUntil("the session to start") { model.sessionState == .front }
        try await gradeUntilDone(model)

        #expect(model.sessionState == .done(reviewed: 20, dueCompleteness: .lowerBound))
        let headline = String(localized: ReviewSessionView.doneHeadline(dueCompleteness: .lowerBound))
        #expect(headline == "More cards are due")
        #expect(headline != "All caught up")
    }

    @Test("finishing a complete deck is still 'All caught up'")
    func finishingACompleteDeckIsCaughtUp() async throws {
        let model = ReviewsModel(repository: makePagedRepository(page: .shortUnsaid))
        model.startSession()
        try await waitUntil("the session to start") { model.sessionState == .front }
        try await gradeUntilDone(model)

        #expect(model.sessionState == .done(reviewed: 2, dueCompleteness: .exact))
        #expect(String(localized: ReviewSessionView.doneHeadline(dueCompleteness: .exact)) == "All caught up")
    }

    // MARK: - Held legacy rows reach a surface a person can see

    @Test("unattributable legacy grades are counted on the model, not only on disk")
    func legacyHeldGradesReachTheModel() async throws {
        let schema = Schema(PersistenceSchemaV8.models)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelStoreOpener.open(for: schema, configurations: configuration)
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

        let repository = ReviewsRepository(
            apiClient: ReviewsStateClient(deck: .due, gradeSucceeds: true),
            modelContainer: container,
            accountID: "account-a"
        )
        let model = ReviewsModel(repository: repository)
        await model.refresh()

        // Held is not enough: a row nothing counts anywhere a person can see is
        // work that has silently stopped draining.
        #expect(model.legacyHeldGradeCount == 1)
    }
}

// MARK: - Support

/// Waits for a condition the model reaches on its own detached task.
///
/// Bounded by a deadline that RECORDS A FAILURE rather than hanging: an
/// unbounded gate would wedge the whole parallel suite silently. The budget is
/// counted in checks: see `waitUntil` in `AsyncTestSupport`.
@MainActor
private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(10),
    _ condition: () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let interval = Duration.milliseconds(2)
    for _ in 0..<Int(timeout / interval) {
        if condition() { return }
        try await Task.sleep(for: interval)
    }
    if condition() { return }
    Issue.record("Timed out waiting for \(description)", sourceLocation: sourceLocation)
}

private func spokenDueFigure(_ dueCount: Int, _ completeness: ReviewsDueCompleteness) -> String {
    String(AttributedString(localized: ReviewsHeroView.spokenDueFigure(
        dueCount: dueCount, completeness: completeness
    )).characters)
}

/// Grades every card the session presents, bounded so a stuck session fails
/// instead of spinning.
@MainActor
private func gradeUntilDone(_ model: ReviewsModel) async throws {
    for _ in 0..<60 {
        guard model.sessionState == .front, let card = model.currentCard else { return }
        model.revealBack()
        model.grade(.good)
        try await waitUntil("\(card.cardId)'s grade to advance the session") {
            !model.isGrading && model.currentCard?.cardId != card.cardId
        }
    }
    Issue.record("The session never ended")
}

/// A journaled-only repository (no dispatcher): every grade is durable at the
/// tap and advances the session.
@MainActor
private func makePagedRepository(page: ReviewsModelStateTests.ReviewsPage) -> ReviewsRepository {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try? ModelStoreOpener.open(for: schema, configurations: configuration)
    return ReviewsRepository(
        apiClient: ReviewsPageClient(page: page),
        modelContainer: container,
        accountID: "account-a"
    )
}

// Nested in the suite: `EngagementFeatureTests` gains other packages' files
// this wave, so a top-level helper name here could collide.
extension ReviewsModelStateTests {

    /// Due-mode bodies in the deployed shape (`me/reviews/route.ts:85-91`), and
    /// the older shape that carried no `hasMore`.
    enum ReviewsPage: Sendable, CustomStringConvertible {
        /// 20 cards, `hasMore: true`.
        case fullWithMore
        /// 20 cards, `hasMore: false`.
        case fullNoMore
        /// 20 cards, no `hasMore` key.
        case fullUnsaid
        /// 2 cards, no `hasMore` key.
        case shortUnsaid

        var description: String {
            switch self {
            case .fullWithMore: "fullWithMore"
            case .fullNoMore: "fullNoMore"
            case .fullUnsaid: "fullUnsaid"
            case .shortUnsaid: "shortUnsaid"
            }
        }

        var json: String {
            let size = self == .shortUnsaid ? 2 : 20
            let cards = (1...size).map { index in
                #"{"userId":"u","cardId":"page-\#(index)","bookId":"b1","chapterNumber":1,"front":"Q","back":"A","stability":5.2,"difficulty":5,"elapsedDays":3,"scheduledDays":4,"reps":3,"lapses":0,"state":"review","dueAt":"2020-01-01T00:00:00.000Z","lastReviewAt":"2019-12-28T00:00:00.000Z","createdAt":"2019-12-01T00:00:00.000Z","updatedAt":"2019-12-28T00:00:00.000Z","retrievability":0.9}"#
            }.joined(separator: ",")
            switch self {
            case .fullWithMore:
                return #"{"cards":[\#(cards)],"count":20,"items":[\#(cards)],"nextCursor":"eyJrIjoicGFnZS0yMCJ9","hasMore":true}"#
            case .fullNoMore:
                return #"{"cards":[\#(cards)],"count":20,"items":[\#(cards)],"nextCursor":null,"hasMore":false}"#
            case .fullUnsaid:
                return #"{"cards":[\#(cards)],"count":20}"#
            case .shortUnsaid:
                return #"{"cards":[\#(cards)],"count":2}"#
            }
        }
    }
}

/// Serves one fixed due page; a grade is refused offline, so with a journal it
/// is queued and the session advances.
private struct ReviewsPageClient: APIClientProtocol {
    let page: ReviewsModelStateTests.ReviewsPage

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        guard endpoint.path == "/book/me/reviews" else { throw AppError.offline }
        return try JSONCoding.decoder.decode(T.self, from: Data(page.json.utf8))
    }
}

private enum ReviewsStateDeck {
    case due
    case empty
}

@MainActor
private func makeRepository(deck: ReviewsStateDeck?, gradeSucceeds: Bool) -> ReviewsRepository {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try? ModelStoreOpener.open(for: schema, configurations: configuration)
    return ReviewsRepository(
        apiClient: ReviewsStateClient(deck: deck, gradeSucceeds: gradeSucceeds),
        modelContainer: container,
        accountID: "account-a"
    )
}

@MainActor
private func makeFailingRepository() -> ReviewsRepository {
    ReviewsRepository(apiClient: ReviewsFailingClient())
}

/// Serves the deck and lets a test change what the NEXT deck read does, so a
/// refresh over a loaded screen can be made to fail.
private actor ReviewsFlakyDeckClient: APIClientProtocol {
    enum DeckOutcome: Sendable {
        case success
        case failure(AppError)
    }

    private var deckOutcome: DeckOutcome = .success
    private let deckDelay: Duration?

    init(deckDelay: Duration? = nil) {
        self.deckDelay = deckDelay
    }

    func setDeckOutcome(_ outcome: DeckOutcome) {
        deckOutcome = outcome
    }

    nonisolated func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try await handle(endpoint)
    }

    private func handle<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        // A bounded delay only — never a gate that could wedge the suite.
        if let deckDelay {
            try? await Task.sleep(for: deckDelay)
        }
        guard endpoint.path == "/book/me/reviews" else { throw AppError.notFound }
        switch deckOutcome {
        case .failure(let error):
            throw error
        case .success:
            return try JSONCoding.decoder.decode(T.self, from: Data(stateDueDeckJSON.utf8))
        }
    }
}

private struct ReviewsFailingClient: APIClientProtocol {
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw AppError.server(code: "boom", message: "", requestId: nil)
    }
}

/// `deck == nil` models a device that is offline with nothing cached.
private struct ReviewsStateClient: APIClientProtocol {
    let deck: ReviewsStateDeck?
    let gradeSucceeds: Bool

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if endpoint.path == "/book/me/reviews" {
            guard let deck else { throw AppError.offline }
            let json = deck == .due ? stateDueDeckJSON : stateEmptyDeckJSON
            return try JSONCoding.decoder.decode(T.self, from: Data(json.utf8))
        }
        guard gradeSucceeds else { throw AppError.offline }
        return try JSONCoding.decoder.decode(T.self, from: Data(stateGradedCardJSON.utf8))
    }
}

private let stateDueDeckJSON = """
{"cards":[{"cardId":"card-1","bookId":"book-1","chapterId":"chapter-1","front":"Q","back":"A",
"dueAt":"2000-12-31T00:00:00Z","stability":5.0,"difficulty":4.5,"state":"review",
"lastReviewAt":"2000-12-27T00:00:00Z","reps":2,"lapses":0,"elapsedDays":5.0,
"scheduledDays":5,"retrievability":0.9}],"count":1}
"""

private let stateEmptyDeckJSON = """
{"cards":[],"count":0}
"""

private let stateGradedCardJSON = """
{"card":{"cardId":"card-1","bookId":"book-1","chapterId":"chapter-1","front":"Q","back":"A",
"dueAt":"2099-01-31T00:00:00Z","stability":8.0,"difficulty":4.9,"state":"review",
"lastReviewAt":"2001-01-01T00:00:00Z","reps":3,"lapses":0,"elapsedDays":5.0,
"scheduledDays":30,"retrievability":0.9}}
"""
