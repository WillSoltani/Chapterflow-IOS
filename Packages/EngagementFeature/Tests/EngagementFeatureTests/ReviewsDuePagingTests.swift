import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import EngagementFeature

// MARK: - W3-QUIZ-REVIEW DUETOTAL — the due figure is a page, and says so
//
// `GET /book/me/reviews` sends ONE page of due cards (20 by default,
// `app/app/api/book/me/reviews/route.ts:13`), and its `count` is that page's
// length (`:68-71`, `:87`), never the total. `hasMore` and `nextCursor` say
// whether more follow (`:85-91`). Two things follow for the app:
//
// - the reader who works through a full page must be able to reach the rest,
//   without being asked a card she has already answered; and
// - "at least 20" must stay "at least 20" when the deck comes back from the
//   account-scoped cache after a relaunch, and after a confirmed grade recounts
//   the cached page locally.

@Suite("Reviews due paging", .serialized)
@MainActor
struct ReviewsDuePagingTests {

    // MARK: N — the cards after a full page are reachable, once each

    @Test("the remaining due cards are reachable after a full page, and none is asked twice")
    func theRemainingDueCardsAreReachableAfterAFullPage() async throws {
        let ids = (1...25).map { String(format: "due-%02d", $0) }
        // The server refuses due-01 and due-02 (a refusal no retry can change
        // yet; the rows stay owed), and keeps listing due-03 after applying its
        // grade (a stale read). Neither may be asked again.
        let server = DuePagingServer(
            dueIDs: ids,
            refusedIDs: ["due-01", "due-02"],
            staleIDs: ["due-03"]
        )
        let container = try makeReviewsContainer()
        // Offline for hand-off purposes: grades are journaled at the tap and the
        // engine drains them when the test says so, as it would on reconnect.
        let (repository, engine) = makeReviewsStack(
            client: server, container: container, accountID: "account-a", isConnected: { false }
        )
        let model = ReviewsModel(repository: repository)

        await model.refresh()
        guard case .loaded(20, _, .lowerBound) = model.loadState else {
            Issue.record("A full page with more due must load as a lower bound, got \(model.loadState)")
            return
        }

        model.startSession()
        try await waitFor("the first page's session to start") { model.sessionState == .front }
        let firstPage = try await gradeEveryCardOnThePage(model)
        #expect(firstPage == Array(ids.prefix(20)))
        #expect(model.sessionState == .done(reviewed: 20, dueCompleteness: .lowerBound))

        // The session end refreshes the hub; let that read land before the drain
        // so the acknowledgements it consumes are the ones it could know about.
        await server.waitForDeckReads(atLeast: 2)
        await engine.drainPendingWork(userId: "account-a")
        #expect(await repository.pendingGradeCount() == 2)

        model.continueSession()
        try await waitFor("the continuation to present the rest") {
            model.sessionState == .front || model.continueProblem != nil
        }
        #expect(model.continueProblem == nil)
        let secondPage = try await gradeEveryCardOnThePage(model)

        // Exactly the cards the first page could not hold: not the two still
        // owed, not the one the stale read still listed.
        #expect(secondPage == Array(ids.suffix(5)))
        let asked = firstPage + secondPage
        #expect(asked.count == 25)
        #expect(Set(asked).count == asked.count, "A card was asked twice: \(asked)")
        #expect(model.sessionState == .done(reviewed: 25, dueCompleteness: .exact))

        // Continuing re-read page 1; it never followed the offset-fallback cursor
        // (`_lib/list-pagination-core.ts:157-161`).
        #expect(await server.cursorsSent().allSatisfy { $0 == nil })
    }

    @Test("a continuation that finds every listed card still owed says so and stays done")
    func aContinuationWithNothingAnswerableSaysWhy() async throws {
        let ids = (1...25).map { String(format: "owed-%02d", $0) }
        // Every grade is refused, so page 1 is still the same twenty owed cards.
        let server = DuePagingServer(dueIDs: ids, refusedIDs: Set(ids), staleIDs: [])
        let container = try makeReviewsContainer()
        let (repository, _) = makeReviewsStack(
            client: server, container: container, accountID: "account-a", isConnected: { false }
        )
        let model = ReviewsModel(repository: repository)

        model.startSession()
        try await waitFor("the session to start") { model.sessionState == .front }
        _ = try await gradeEveryCardOnThePage(model)

        model.continueSession()
        try await waitFor("the continuation to resolve") { model.continueProblem != nil }
        #expect(model.continueProblem == .nothingAnswerableYet)
        #expect(model.sessionState == .done(reviewed: 20, dueCompleteness: .lowerBound))
    }

    // MARK: O — the floor survives the cache and the local recount

    @Test("a cached lower bound stays a lower bound across relaunch")
    func aCachedLowerBoundStaysALowerBoundAcrossRelaunch() async throws {
        let container = try makeReviewsContainer()
        let server = DuePagingServer(
            dueIDs: (1...25).map { String(format: "cached-%02d", $0) }, refusedIDs: [], staleIDs: []
        )
        let firstLaunch = ReviewsRepository(apiClient: server, modelContainer: container, accountID: "account-a")
        let online = try await firstLaunch.fetchDueCards()
        #expect(online.dueCompleteness == .lowerBound)

        // Relaunch, offline: the only deck there is the one the cache kept.
        let relaunched = ReviewsRepository(
            apiClient: ReviewsOfflineDeckClient(), modelContainer: container, accountID: "account-a"
        )
        let cached = try await relaunched.fetchDueCards()
        #expect(cached.isFromCache)
        #expect(cached.dueCount == 20)
        #expect(cached.dueCompleteness == .lowerBound)

        let model = ReviewsModel(repository: relaunched)
        await model.refresh()
        guard case .loaded(let dueCount, _, let completeness) = model.loadState else {
            Issue.record("Expected the cached deck on the hub, got \(model.loadState)")
            return
        }
        #expect(dueCount == 20)
        #expect(completeness == .lowerBound)
        #expect(
            spoken(ReviewsHeroView.spokenDueFigure(dueCount: dueCount, completeness: completeness))
                == "At least 20 cards due today"
        )
    }

    @Test("a cache row written before the fact existed is unknown, never exact")
    func aPrePackageCacheRowIsUnknown() async throws {
        let container = try makeReviewsContainer()
        // The envelope as the base build wrote it: cards and dueCount, nothing else.
        let legacy = LegacyEnvelope(cards: [dueCard(id: "legacy-1"), dueCard(id: "legacy-2")], dueCount: 2)
        let json = try #require(String(data: JSONCoding.encoder.encode(legacy), encoding: .utf8))
        let context = ModelContext(container)
        context.insert(CachedKeyValue(key: "engagement.reviews.account-a", value: json))
        try context.save()

        let relaunched = ReviewsRepository(
            apiClient: ReviewsOfflineDeckClient(), modelContainer: container, accountID: "account-a"
        )
        let cached = try await relaunched.fetchDueCards()
        #expect(cached.cards.map(\.cardId) == ["legacy-1", "legacy-2"])
        #expect(cached.dueCompleteness == .unknown)
    }

    @Test("a confirmed grade's local recount never turns a lower bound into an exact figure")
    func aConfirmedGradeNeverTurnsALowerBoundExact() async throws {
        let ids = (1...25).map { String(format: "recount-%02d", $0) }
        let server = DuePagingServer(dueIDs: ids, refusedIDs: [], staleIDs: [])
        // No durable store: the grade is sent directly, confirmed, and applied
        // to the cached page by `replaceInCache`.
        let repository = ReviewsRepository(apiClient: server)
        let first = try await repository.fetchDueCards()
        #expect(first.dueCompleteness == .lowerBound)

        let receipt = try await repository.gradeCard(dueCard(id: "recount-01"), grade: .good)
        #expect(receipt.durability == .confirmed)

        let recounted = try await repository.fetchDueCards()
        #expect(recounted.dueCount == 19)
        #expect(recounted.dueCompleteness == .lowerBound)
    }

    // MARK: - Helpers

    /// Reveals and grades every card the session presents until it is done,
    /// returning the card ids in the order they were asked.
    private func gradeEveryCardOnThePage(_ model: ReviewsModel) async throws -> [String] {
        var asked: [String] = []
        while model.sessionState == .front {
            let card = try #require(model.currentCard)
            asked.append(card.cardId)
            model.revealBack()
            model.grade(.good)
            try await waitFor("\(card.cardId)'s grade to advance the session") {
                !model.isGrading && model.currentCard?.cardId != card.cardId
            }
            if asked.count > 60 {
                Issue.record("The session never ended: \(asked)")
                break
            }
        }
        return asked
    }

    /// Bounded: records a failure instead of hanging the suite. The budget is
    /// counted in checks, so a main-actor stall does not use it up: see `waitUntil`.
    private func waitFor(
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

    private func spoken(_ resource: LocalizedStringResource) -> String {
        String(AttributedString(localized: resource).characters)
    }

    private struct LegacyEnvelope: Encodable {
        let cards: [FsrsCard]
        let dueCount: Int
    }
}

// MARK: - A paging server

/// Serves `GET /book/me/reviews` the way the deployed route does — the first
/// 20 due cards, `count` = page length, `items`, `nextCursor`, `hasMore`
/// (`me/reviews/route.ts:72-91`) — and applies `POST /book/me/reviews/{id}` by
/// taking the card out of the due list.
private actor DuePagingServer: APIClientProtocol {

    private var dueIDs: [String]
    private let refusedIDs: Set<String>
    private let staleIDs: Set<String>
    private var cursors: [String?] = []

    init(dueIDs: [String], refusedIDs: Set<String>, staleIDs: Set<String>) {
        self.dueIDs = dueIDs
        self.refusedIDs = refusedIDs
        self.staleIDs = staleIDs
    }

    func cursorsSent() -> [String?] { cursors }

    func waitForDeckReads(atLeast count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        // Generous, because this actor keeps polling while the main actor, which the
        // awaited read needs, is stalled. A satisfied wait returns at once.
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while ContinuousClock.now < deadline {
            if cursors.count >= count { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("Timed out waiting for \(count) deck read(s)", sourceLocation: sourceLocation)
    }

    nonisolated func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try await handle(endpoint)
    }

    private func handle<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if endpoint.path == "/book/me/reviews" {
            cursors.append(endpoint.query.first { $0.name == "cursor" }?.value)
            let page = Array(dueIDs.prefix(20))
            let hasMore = dueIDs.count > page.count
            return try decode(Self.pageJSON(page, hasMore: hasMore))
        }
        guard endpoint.path.hasPrefix("/book/me/reviews/") else { throw AppError.notFound }
        let cardID = String(endpoint.path.dropFirst("/book/me/reviews/".count))
        if refusedIDs.contains(cardID) { throw AppError.invalidInput("rating") }
        if !staleIDs.contains(cardID) { dueIDs.removeAll { $0 == cardID } }
        return try decode(#"{"card":\#(Self.cardJSON(cardID, dueAt: "2099-01-01T00:00:00.000Z"))}"#)
    }

    private func decode<T: Decodable>(_ json: String) throws -> T {
        try JSONCoding.decoder.decode(T.self, from: Data(json.utf8))
    }

    /// The deployed card shape (`me/reviews/route.ts:85-91`, contract fixture in
    /// the package brief).
    private static func cardJSON(_ id: String, dueAt: String) -> String {
        #"{"userId":"u","cardId":"\#(id)","bookId":"b1","chapterNumber":1,"front":"Q \#(id)","back":"A","stability":5.2,"difficulty":5,"elapsedDays":3,"scheduledDays":4,"reps":3,"lapses":0,"state":"review","dueAt":"\#(dueAt)","lastReviewAt":"2019-12-28T00:00:00.000Z","createdAt":"2019-12-01T00:00:00.000Z","updatedAt":"2019-12-28T00:00:00.000Z","retrievability":0.9}"#
    }

    private static func pageJSON(_ ids: [String], hasMore: Bool) -> String {
        let cards = ids.map { cardJSON($0, dueAt: "2020-01-01T00:00:00.000Z") }.joined(separator: ",")
        let cursor = hasMore ? #""eyJrIjoibmV4dCJ9""# : "null"
        return #"{"cards":[\#(cards)],"count":\#(ids.count),"items":[\#(cards)],"nextCursor":\#(cursor),"hasMore":\#(hasMore)}"#
    }
}
