import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import EngagementFeature

/// A cancelled Engagement request is cancellation, never a failure (V4-02, the
/// CR2-networking-auth-core-11 remainder; W6-ACCOUNT-PRIVACY invariants 1-2).
///
/// `URLSession` reports a cancelled task as `URLError(.cancelled)` (or the
/// `NSError` it bridges from), not `CancellationError`. A site that caught only
/// the latter let a cancelled request fall through to its failure branch and
/// show transport text ("cancelled") as an error. Every converted site now uses
/// CoreKit's `Error.isCancellation`; one case per site, each over the three
/// shapes, in the style of `QuizCancellationTests`.
///
/// ReviewsModel.swift `grade` receives what ReviewsRepository's
/// `gradeWithoutDurableStore` rethrows: the cancellation in the shape it
/// arrived in. The `reviewsGrade` case drives both sites together; a revert of
/// either one alone sends a wrapped cancellation to a failure branch (the
/// repository's "not saved" receipt, or the model's grade error).
@Suite("Wrapped cancellation is silent in Engagement (V4-02)")
@MainActor
struct WrappedCancellationTests {

    /// The three shapes a cancelled request arrives in.
    enum Shape: String, CaseIterable, Sendable {
        case cancellationError, urlErrorCancelled, bridgedNSError

        var error: any Error {
            switch self {
            case .cancellationError: CancellationError()
            case .urlErrorCancelled: URLError(.cancelled)
            case .bridgedNSError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            }
        }
    }

    // MARK: - Load models (BadgesModel :109, JourneysModel :121, JourneyDetailModel :177, TierModel :141)

    @Test("BadgesModel: a cancelled refresh shows no error and keeps the prior state", arguments: Shape.allCases)
    func badgesRefresh(_ shape: Shape) async {
        let model = BadgesModel(repository: EngagementRepository(apiClient: CancellingClient(shape: shape)))
        await model.refresh()
        if case .error(let error) = model.loadState {
            Issue.record("a cancellation rendered as an error: \(error)")
        }
        guard case .loading = model.loadState else {
            Issue.record("the prior state must stay on screen, got \(model.loadState)")
            return
        }
        #expect(model.refreshFailure == nil)
    }

    @Test("JourneysModel: a cancelled refresh shows no error and keeps the prior state", arguments: Shape.allCases)
    func journeysRefresh(_ shape: Shape) async {
        let model = JourneysModel(
            repository: JourneysRepository(apiClient: CancellingClient(shape: shape)),
            celebrationPresenter: CelebrationPresenter()
        )
        await model.refresh()
        if case .error(let error) = model.loadState {
            Issue.record("a cancellation rendered as an error: \(error)")
        }
        guard case .loading = model.loadState else {
            Issue.record("the prior state must stay on screen, got \(model.loadState)")
            return
        }
        #expect(model.refreshFailure == nil)
    }

    @Test("JourneyDetailModel: a cancelled refresh shows no error and keeps the prior state", arguments: Shape.allCases)
    func journeyDetailRefresh(_ shape: Shape) async {
        let journey = JourneyCatalogItem(
            journeyId: "j-cancel", title: "Habits", description: "d", durationWeeks: 4, books: [],
            completionBadge: nil, bonusFlowPoints: 0, gradient: nil
        )
        let model = JourneyDetailModel(
            journey: journey,
            repository: JourneysRepository(apiClient: CancellingClient(shape: shape)),
            celebrationPresenter: CelebrationPresenter()
        )
        await model.refresh()
        if case .error(let error) = model.loadState {
            Issue.record("a cancellation rendered as an error: \(error)")
        }
        guard case .loading = model.loadState else {
            Issue.record("the prior state must stay on screen, got \(model.loadState)")
            return
        }
        #expect(model.refreshFailure == nil)
    }

    @Test("TierModel: a cancelled refresh shows no error and keeps the prior state", arguments: Shape.allCases)
    func tierRefresh(_ shape: Shape) async {
        let model = TierModel(
            repository: EngagementRepository(apiClient: CancellingClient(shape: shape)),
            celebrationPresenter: CelebrationPresenter()
        )
        await model.refresh()
        if case .error(let error) = model.loadState {
            Issue.record("a cancellation rendered as an error: \(error)")
        }
        guard case .loading = model.loadState else {
            Issue.record("the prior state must stay on screen, got \(model.loadState)")
            return
        }
        #expect(model.refreshFailure == nil)
    }

    // MARK: - Reviews (ReviewsModel :228, :321, :373, :436; ReviewsRepository :366)

    @Test("ReviewsModel.refresh: a cancelled deck read shows no error", arguments: Shape.allCases)
    func reviewsRefresh(_ shape: Shape) async {
        let client = ReviewsCancellingClient(shape: shape, deck: .cancelled)
        let model = ReviewsModel(repository: ReviewsRepository(apiClient: client))
        await model.refresh()
        #expect(!Self.isFailure(model.loadState), "a cancellation rendered as a failure: \(model.loadState)")
        #expect(model.refreshFailure == nil)
        #expect(!model.isRefreshing)
    }

    @Test("ReviewsModel.startSession: a cancelled deck read opens nothing and shows no error", arguments: Shape.allCases)
    func reviewsStartSession(_ shape: Shape) async {
        let client = ReviewsCancellingClient(shape: shape, deck: .cancelled)
        let model = ReviewsModel(repository: ReviewsRepository(apiClient: client))
        model.startSession()
        await waitUntil { client.deckReads.value >= 1 }
        #expect(client.deckReads.value >= 1, "the session start must reach the transport")
        // Bounded: a failure lands within this window; cancellation never does.
        await waitUntil(timeout: .seconds(2)) { Self.isFailure(model.loadState) || model.refreshFailure != nil }
        #expect(!Self.isFailure(model.loadState), "a cancellation rendered as a failure: \(model.loadState)")
        #expect(model.refreshFailure == nil)
        #expect(model.sessionState == .inactive)
    }

    @Test("ReviewsModel.grade: a cancelled grade send is not reported as an unsaved grade", arguments: Shape.allCases)
    func reviewsGrade(_ shape: Shape) async {
        // No durable store: the grade goes straight to the wire
        // (`ReviewsRepository.gradeWithoutDurableStore`, :366), and its
        // cancellation reaches `ReviewsModel.grade` (:373).
        let client = ReviewsCancellingClient(shape: shape, deck: .due)
        let model = ReviewsModel(repository: ReviewsRepository(apiClient: client))
        model.startSession()
        await waitUntil { model.sessionState == .front }
        #expect(model.sessionState == .front)
        model.revealBack()
        model.grade(.good)
        await waitUntil { client.gradeSends.value >= 1 }
        #expect(client.gradeSends.value >= 1, "the grade must reach the transport")
        await waitUntil(timeout: .seconds(2)) { model.lastGradeWasNotSaved || model.gradeError != nil }
        #expect(!model.lastGradeWasNotSaved, "a cancelled send is not a grade that could not be saved")
        #expect(model.gradeError == nil)
        #expect(model.sessionState == .back, "the card stays where it was")
    }

    /// The repository half of `reviewsGrade`, alone: what reaches
    /// `ReviewsModel.grade` is the cancellation exactly as the transport threw
    /// it, never one normalized to `CancellationError` (which would leave the
    /// model's own site unexercised by the two wrapped shapes).
    @Test("ReviewsRepository.gradeCard: a cancelled send is rethrown in the shape it arrived in", arguments: Shape.allCases)
    func reviewsRepositoryRethrowsTheShape(_ shape: Shape) async throws {
        let repository = ReviewsRepository(apiClient: ReviewsCancellingClient(shape: shape, deck: .due))
        let card = try #require(try await repository.fetchDueCards().cards.first)
        do {
            let receipt = try await repository.gradeCard(card, grade: .good)
            Issue.record("a cancelled send must throw, got \(receipt.durability)")
        } catch {
            let thrown = error as NSError, sent = shape.error as NSError
            #expect(thrown.domain == sent.domain && thrown.code == sent.code, "rethrown as \(thrown.domain) \(thrown.code)")
            #expect((error is CancellationError) == (shape == .cancellationError))
        }
    }

    @Test("ReviewsModel.continueSession: a cancelled re-read reports no problem", arguments: Shape.allCases)
    func reviewsContinueSession(_ shape: Shape) async throws {
        let client = ReviewsCancellingClient(shape: shape, deck: .dueWithMore)
        let container = try makeReviewsContainer()
        // Durable and offline: the grade is journaled at the tap, so the session
        // reaches `.done` over a page that is only a lower bound.
        let repository = ReviewsRepository(
            apiClient: client, modelContainer: container, accountID: "account-a", isConnected: { false }
        )
        let model = ReviewsModel(repository: repository)
        model.startSession()
        await waitUntil { model.sessionState == .front }
        model.revealBack()
        model.grade(.good)
        await waitUntil { if case .done = model.sessionState { return true } else { return false } }
        guard case .done(_, let completeness) = model.sessionState, completeness != .exact else {
            Issue.record("the session must end over a non-exact page, got \(model.sessionState)")
            return
        }

        client.deck.set(.cancelled)
        model.continueSession()
        #expect(model.isContinuing)
        await waitUntil { !model.isContinuing }
        #expect(!model.isContinuing, "a cancelled continuation must stop spinning")
        #expect(model.continueProblem == nil, "a cancellation is not 'could not load'")
        if case .done = model.sessionState {} else {
            Issue.record("the session stays done, got \(model.sessionState)")
        }
    }

    private static func isFailure(_ state: ReviewsModel.LoadState) -> Bool {
        switch state {
        case .offline, .error: true
        case .idle, .loading, .loaded: false
        }
    }
}

// MARK: - Doubles

/// Throws the shape for every request.
private struct CancellingClient: APIClientProtocol {
    let shape: WrappedCancellationTests.Shape

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw shape.error
    }
}

/// A thread-safe counter / box the tests read from the main actor.
private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    // concurrency-invariant: every access goes through `lock`.
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

/// Serves the review deck (or cancels it), and cancels every grade send.
private struct ReviewsCancellingClient: APIClientProtocol {
    enum Deck: Sendable { case due, dueWithMore, cancelled }

    let shape: WrappedCancellationTests.Shape
    let deck: LockedBox<Deck>
    let deckReads = LockedBox(0)
    let gradeSends = LockedBox(0)

    init(shape: WrappedCancellationTests.Shape, deck: Deck) {
        self.shape = shape
        self.deck = LockedBox(deck)
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        guard endpoint.path == "/book/me/reviews" else {
            gradeSends.mutate { $0 += 1 }
            throw shape.error
        }
        deckReads.mutate { $0 += 1 }
        switch deck.value {
        case .cancelled:
            throw shape.error
        case .due:
            return try JSONCoding.decoder.decode(T.self, from: Data(Self.deckJSON(hasMore: false).utf8))
        case .dueWithMore:
            return try JSONCoding.decoder.decode(T.self, from: Data(Self.deckJSON(hasMore: true).utf8))
        }
    }

    private static func deckJSON(hasMore: Bool) -> String {
        """
        {"cards":[{"cardId":"card-1","bookId":"book-1","chapterId":"chapter-1","front":"Q","back":"A",
        "dueAt":"2000-12-31T00:00:00Z","stability":5.0,"difficulty":4.5,"state":"review",
        "lastReviewAt":"2000-12-27T00:00:00Z","reps":2,"lapses":0,"elapsedDays":5.0,
        "scheduledDays":5,"retrievability":0.9}],"count":1,"hasMore":\(hasMore)\(hasMore ? #","nextCursor":"c-1""# : "")}
        """
    }
}
