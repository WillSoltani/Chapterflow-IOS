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
        guard case .loaded(let dueCount, _) = model.loadState else {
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
}

// MARK: - Support

/// Waits for a condition the model reaches on its own detached task.
///
/// Bounded by a deadline that RECORDS A FAILURE rather than hanging: an
/// unbounded gate would wedge the whole parallel suite silently.
@MainActor
private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(10),
    _ condition: () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    Issue.record("Timed out waiting for \(description)", sourceLocation: sourceLocation)
}

private enum ReviewsStateDeck {
    case due
    case empty
}

@MainActor
private func makeRepository(deck: ReviewsStateDeck?, gradeSucceeds: Bool) -> ReviewsRepository {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try? ModelContainer(for: schema, configurations: configuration)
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
