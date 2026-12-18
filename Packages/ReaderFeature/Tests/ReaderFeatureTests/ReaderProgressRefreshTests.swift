import Foundation
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import ReaderFeature

// Invariant 9 (W3-READER-LOOP): after a server-graded pass the reader re-reads
// the unlock from the side-effect-free `GET /book/me/progress`, never from a
// chapter GET (which runs `ensureUserBookStarted`).
//
// Fixture: the body the deployed route builds,
// `~/cf-wt/backend-ref/app/app/api/book/me/progress/route.ts:40-53`
// (`summary` keys from `summarizeProgress`, `_lib/progress-repo.ts:469-475`;
// one row per started book).

@Suite("Reader progress refresh (GET /book/me/progress)")
struct ReaderProgressRefreshTests {

    private static let deployedBody = """
    {
      "summary": { "booksStarted": 2, "booksCompleted": 0, "chaptersCompleted": 1, "averageBestScore": 100,
                   "plan": "FREE", "freeBookSlots": 2, "unlockedBooksCount": 2 },
      "books": [
        { "bookId": "deep-work", "pinnedBookVersion": 1, "currentChapterNumber": 1,
          "unlockedThroughChapterNumber": 1, "completedChapters": [], "bestScoreByChapter": {},
          "lastOpenedAt": "2026-10-01T10:00:00.000Z", "lastActiveAt": "2026-10-01T10:00:00.000Z",
          "updatedAt": "2026-10-01T10:00:00.000Z" },
        { "bookId": "atomic-habits", "pinnedBookVersion": 3, "currentChapterNumber": 2,
          "unlockedThroughChapterNumber": 2, "completedChapters": [1], "bestScoreByChapter": { "1": 100 },
          "lastOpenedAt": "2026-10-02T08:00:00.000Z", "lastActiveAt": "2026-10-02T08:05:00.000Z",
          "updatedAt": "2026-10-02T08:05:00.000Z" }
      ]
    }
    """

    @MainActor
    private static func repository(_ client: MockAPIClient) -> LiveReaderRepository {
        LiveReaderRepository(
            client: client,
            store: KeyValueStore(defaults: UserDefaults(suiteName: "refresh.\(UUID().uuidString)")!),
            container: nil,
            isConnected: { true },
            accountID: "user-a",
            workPermit: SessionWorkPermit()
        )
    }

    @Test("reads this book's row from the deployed body, bypassing the URL cache")
    @MainActor
    func readsThisBooksRow() async throws {
        let client = MockAPIClient()
        await client.setStub(.success(Data(Self.deployedBody.utf8)), for: "/book/me/progress")
        let progress = try #require(try await Self.repository(client).fetchBookProgress(bookId: "atomic-habits"))
        #expect(progress.unlockedThroughChapterNumber == 2)
        #expect(progress.currentChapterNumber == 2)
        #expect(progress.completedChapters == [1])
        #expect(await client.cacheBypassingPaths == ["/book/me/progress"])
        #expect(await client.recordedEndpoints.map(\.method) == [.get])
    }

    @Test("a book with no row is unknown (nil), never a fabricated chapter-1 progress")
    @MainActor
    func absentBookIsUnknown() async throws {
        let client = MockAPIClient()
        await client.setStub(.success(Data(Self.deployedBody.utf8)), for: "/book/me/progress")
        #expect(try await Self.repository(client).fetchBookProgress(bookId: "the-one-thing") == nil)
    }

    @Test("a row without its unlock number fails the read instead of defaulting the gate")
    @MainActor
    func rowWithoutGateFails() async {
        let client = MockAPIClient()
        let body = #"{ "summary": {}, "books": [ { "bookId": "atomic-habits", "currentChapterNumber": 2, "completedChapters": [1] } ] }"#
        await client.setStub(.success(Data(body.utf8)), for: "/book/me/progress")
        await #expect(throws: (any Error).self) {
            _ = try await Self.repository(client).fetchBookProgress(bookId: "atomic-habits")
        }
    }

    // V3-09 (W4-CI-LANES): `books[]` decodes lossily. A malformed sibling row no
    // longer takes this book's row down with it; the requested book's own
    // malformed row still fails the read (nil would claim "no row").

    @Test("fetchBookProgress returns b1 when a sibling row (b2) is malformed or null")
    @MainActor
    func fetchBookProgressSurvivesAMalformedSiblingRow() async throws {
        let client = MockAPIClient()
        await client.setStub(.success(Data(ReaderProgressRowsEvolutionTests.corruptBody.utf8)), for: "/book/me/progress")
        let progress = try #require(try await Self.repository(client).fetchBookProgress(bookId: "b1"))
        #expect(progress.currentChapterNumber == 2)
        #expect(progress.unlockedThroughChapterNumber == 2)
        #expect(progress.completedChapters == [1])
    }

    @Test("fetchBookProgress fails for the requested book's own malformed row, never nil")
    @MainActor
    func fetchBookProgressFailsForItsOwnMalformedRow() async {
        let client = MockAPIClient()
        await client.setStub(.success(Data(ReaderProgressRowsEvolutionTests.corruptBody.utf8)), for: "/book/me/progress")
        await #expect(throws: (any Error).self) {
            _ = try await Self.repository(client).fetchBookProgress(bookId: "b2")
        }
    }

    @Test("fetchBookProgress is nil for a book with no row beside a malformed one")
    @MainActor
    func fetchBookProgressAbsentBesideMalformedIsUnknown() async throws {
        let client = MockAPIClient()
        await client.setStub(.success(Data(ReaderProgressRowsEvolutionTests.corruptBody.utf8)), for: "/book/me/progress")
        #expect(try await Self.repository(client).fetchBookProgress(bookId: "b3") == nil)
    }
}
