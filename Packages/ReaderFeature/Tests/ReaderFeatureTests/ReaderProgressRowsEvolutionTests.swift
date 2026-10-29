import Foundation
import Testing
import Models
@testable import ReaderFeature

// V3-09 (W4-CI-LANES): the RF2 server-evolution contract requires a collection of
// server items to decode lossily. `GET /book/me/progress` (`progress.get`) rows are
// `books[]`; one malformed or `null` element must be dropped while every other row
// survives with its values.
//
// Row shape: the deployed route,
// `~/cf-wt/backend-ref@ef6f6a7ee app/app/api/book/me/progress/route.ts:42-52`. The
// gate fields stay required inside a row: the route always emits them
// (`_lib/progress-repo.ts:257-259` defaults them server-side with `?? 1` /
// `parseNumberArray`), so a row without one is malformed, never defaulted here.
// The body is the brief's red-proof body (b2 has no `unlockedThroughChapterNumber`)
// plus one `null` element.

@Suite("Progress rows evolution (GET /book/me/progress books[])")
struct ReaderProgressRowsEvolutionTests {

    static let corruptBody = """
    {
      "summary": {},
      "books": [
        { "bookId": "b1", "currentChapterNumber": 2, "unlockedThroughChapterNumber": 2, "completedChapters": [1] },
        { "bookId": "b2", "currentChapterNumber": 1, "completedChapters": [] },
        null
      ]
    }
    """

    @Test("a gate-less row and a null element are dropped; the valid row survives with its values")
    func progressRowsEvolutionDropsMalformedRows() throws {
        let rows = try JSONDecoder.chapterFlow.decode(ReaderProgressRows.self, from: Data(Self.corruptBody.utf8))
        #expect(rows.books.map(\.bookId) == ["b1"])
        let b1 = try #require(rows.books.first)
        #expect(b1.progress.currentChapterNumber == 2)
        #expect(b1.progress.unlockedThroughChapterNumber == 2)
        #expect(b1.progress.completedChapters == [1])
    }

    @Test("a body without books[] still fails: a missing collection is unknown, never empty")
    func progressRowsEvolutionMissingBooksFails() {
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder.chapterFlow.decode(ReaderProgressRows.self, from: Data(#"{ "summary": {} }"#.utf8))
        }
    }
}
