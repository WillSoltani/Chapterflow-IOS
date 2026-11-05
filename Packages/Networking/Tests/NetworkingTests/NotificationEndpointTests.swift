import Foundation
import Testing
@testable import Networking

/// `GET /book/me/notifications` pagination (CL-097).
///
/// Deployed `app/app/api/book/me/notifications/route.ts:33-40` reads `limit` and
/// `cursor` from the query (`_lib/list-pagination-core.ts:35-56`): absent
/// parameters reproduce the first page at the default size, and `cursor` is the
/// opaque `nextCursor` of the previous page, sent back verbatim.
@Suite("Endpoint — notifications inbox pagination")
struct NotificationEndpointTests {

    @Test("the first page request carries no query")
    func firstPageHasNoQuery() {
        let endpoint = Endpoints.getNotifications()

        #expect(endpoint.method == .get)
        #expect(endpoint.path == "/book/me/notifications")
        #expect(endpoint.query.isEmpty)
        #expect(endpoint.requiresAuth)
    }

    @Test("the next page request carries cursor")
    func nextPageCarriesCursor() {
        let cursor = "eyJQSyI6InUxIiwiU0siOiJOT1RJRiM1MSJ9"
        let endpoint = Endpoints.getNotifications(cursor: cursor)

        #expect(endpoint.method == .get)
        #expect(endpoint.path == "/book/me/notifications")
        // Exactly one item: no `limit` (the server's default of 50 is the page
        // the first request got), and the cursor unaltered.
        #expect(endpoint.query == [URLQueryItem(name: "cursor", value: cursor)])
        #expect(endpoint.requiresAuth)
    }

    @Test("an empty cursor asks for the first page, never for cursor=")
    func emptyCursorIsTheFirstPage() {
        // list-pagination-core.ts:53-54 treats a blank cursor as absent; sending
        // one would only hide that the client lost its place.
        #expect(Endpoints.getNotifications(cursor: "").query.isEmpty)
        #expect(Endpoints.getNotifications(cursor: nil).query.isEmpty)
    }

    @Test("the review reminder deck asks for every card with mode=all and nothing else")
    func reviewReminderDeckAsksForTheWholeDeck() {
        // me/reviews/route.ts:33-47: mode=all with no limit/cursor is the full
        // card set with each dueAt; the default mode=due page holds only cards
        // already due, so it can never name the next due date.
        let endpoint = Endpoints.getAllReviewCards()

        #expect(endpoint.method == .get)
        #expect(endpoint.path == "/book/me/reviews")
        #expect(endpoint.query == [URLQueryItem(name: "mode", value: "all")])
        #expect(endpoint.requiresAuth)
    }
}
