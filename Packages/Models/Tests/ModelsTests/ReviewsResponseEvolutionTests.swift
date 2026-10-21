import Foundation
import Testing
@testable import Models

// MARK: - ReviewsResponse: the deployed due-mode page (DUEPAGE)
//
// `GET /book/me/reviews` (default `mode=due`) at the deployed backend
// `ef6f6a7ee`, `app/app/api/book/me/reviews/route.ts:85-91`:
//
//     return bookOk({
//       cards: page.items.map((card) => ({ ...card, retrievability: getRetrievability(card, now) })),
//       count: page.items.length,
//       items: page.items.map((card) => ({ ...card, retrievability: getRetrievability(card, now) })),
//       nextCursor: page.nextCursor,
//       hasMore: page.hasMore,
//     });
//
// `count` is the length of THIS page (default 20, `route.ts:13-14`), never the
// total due. `hasMore` is `nextIndex < allDue.length` and `nextCursor` is a
// base64url cursor or `null` (`_lib/list-pagination-core.ts:164-174`).
//
// Unknown is not empty: a body that does not say whether more is due decodes
// `hasMore` as `nil`, never `false`; a body without `count` that carried cards
// never reports zero due.

private func reviewsJSON(_ string: String) -> Data {
    Data(string.utf8)
}

/// One deployed card object (the `...card` spread plus `retrievability`).
private let deployedCard = #"{"userId":"u","cardId":"c1","bookId":"b1","chapterNumber":1,"front":"Q","back":"A","stability":5.2,"difficulty":5,"elapsedDays":3,"scheduledDays":4,"reps":3,"lapses":0,"state":"review","dueAt":"2020-01-01T00:00:00.000Z","lastReviewAt":"2019-12-28T00:00:00.000Z","createdAt":"2019-12-01T00:00:00.000Z","updatedAt":"2019-12-28T00:00:00.000Z","retrievability":0.9}"#

@Suite("ReviewsResponse deployed pagination envelope")
struct ReviewsResponseEvolutionTests {

    @Test("the deployed last page decodes as complete")
    func deployedLastPage() throws {
        let data = reviewsJSON(#"{"cards":[\#(deployedCard)],"count":1,"items":[\#(deployedCard)],"nextCursor":null,"hasMore":false}"#)
        let response = try JSONDecoder.chapterFlow.decode(ReviewsResponse.self, from: data)
        #expect(response.cards.map(\.cardId) == ["c1"])
        #expect(response.dueCount == 1)
        #expect(response.hasMore == false)
        #expect(response.nextCursor == nil)
    }

    @Test("a deployed page with more due keeps hasMore and the cursor")
    func deployedPageWithMore() throws {
        let data = reviewsJSON(#"{"cards":[\#(deployedCard)],"count":1,"items":[\#(deployedCard)],"nextCursor":"eyJrIjoiYzEiLCJvIjoxfQ","hasMore":true}"#)
        let response = try JSONDecoder.chapterFlow.decode(ReviewsResponse.self, from: data)
        #expect(response.dueCount == 1)
        #expect(response.hasMore == true)
        #expect(response.nextCursor == "eyJrIjoiYzEiLCJvIjoxfQ")
    }

    @Test("an absent hasMore is unknown, never false")
    func absentHasMoreIsUnknown() throws {
        let data = reviewsJSON(#"{"cards":[\#(deployedCard)],"count":1}"#)
        let response = try JSONDecoder.chapterFlow.decode(ReviewsResponse.self, from: data)
        #expect(response.hasMore == nil)
        #expect(response.nextCursor == nil)
    }

    @Test("a malformed hasMore is unknown and the page survives")
    func malformedHasMoreIsUnknown() throws {
        let data = reviewsJSON(#"{"cards":[\#(deployedCard)],"count":1,"hasMore":"yes","nextCursor":7}"#)
        let response = try JSONDecoder.chapterFlow.decode(ReviewsResponse.self, from: data)
        #expect(response.cards.count == 1)
        #expect(response.hasMore == nil)
        #expect(response.nextCursor == nil)
    }

    @Test("an absent count with cards present is at least the cards decoded")
    func absentCountWithCardsIsNotZero() throws {
        let data = reviewsJSON(#"{"cards":[\#(deployedCard),\#(deployedCard)]}"#)
        let response = try JSONDecoder.chapterFlow.decode(ReviewsResponse.self, from: data)
        #expect(response.cards.count == 2)
        #expect(response.dueCount >= 2)
    }

    @Test("the canonical bundle body and the dueCount alias still decode")
    func canonicalBundleAndAlias() throws {
        let bundle = try JSONDecoder.chapterFlow.decode(
            ReviewsResponse.self, from: reviewsJSON(#"{"cards":[],"count":0}"#)
        )
        #expect(bundle.cards.isEmpty)
        #expect(bundle.dueCount == 0)
        #expect(bundle.hasMore == nil)

        let alias = try JSONDecoder.chapterFlow.decode(
            ReviewsResponse.self, from: reviewsJSON(#"{"cards":[],"dueCount":3}"#)
        )
        #expect(alias.dueCount == 3)
    }

    @Test("encoding keeps the canonical shape and round-trips the page facts")
    func encodingRoundTrips() throws {
        let unknown = try JSONEncoder().encode(ReviewsResponse(cards: [], dueCount: 0))
        let unknownObject = try #require(try JSONSerialization.jsonObject(with: unknown) as? [String: Any])
        #expect(Set(unknownObject.keys) == ["cards", "count"])

        let paged = ReviewsResponse(cards: [], dueCount: 20, hasMore: true, nextCursor: "cursor-1")
        let decoded = try JSONDecoder.chapterFlow.decode(
            ReviewsResponse.self, from: try JSONEncoder().encode(paged)
        )
        #expect(decoded.dueCount == 20)
        #expect(decoded.hasMore == true)
        #expect(decoded.nextCursor == "cursor-1")
    }
}
