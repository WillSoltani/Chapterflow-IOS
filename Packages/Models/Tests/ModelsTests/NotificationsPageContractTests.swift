import Testing
import Foundation
@testable import Models

// MARK: - Deployed-shape contract: GET /book/me/notifications pagination (CL-097)
//
// Every fixture is raw bytes, never a round-tripped Swift model. Provenance: the
// deployed backend `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
// `app/app/api/book/me/notifications/route.ts:47-53`:
//
//     return bookOk({
//       notifications: page.items,
//       unreadCount,
//       items: page.items,
//       nextCursor: page.lastEvaluatedKey ? encodeListCursor(page.lastEvaluatedKey) : null,
//       hasMore: Boolean(page.lastEvaluatedKey),
//     });
//
// Rows are `toNotificationItem` (`_lib/notifications-repo.ts:200-215`), which
// always sets `title`, `body` and `createdAt` (`String(item.x ?? "")`), for every
// row of every page (`listNotificationsPage`, `:287`).

private func decode(_ json: String) throws -> NotificationsResponse {
    try JSONDecoder.chapterFlow.decode(NotificationsResponse.self, from: Data(json.utf8))
}

private let deployedRow = #"""
{"userId":"u1","notificationId":"n-51","type":"badge_earned","title":"Badge earned","body":"First chapter","channel":"in_app","readAt":null,"metadata":{"badgeId":"first_chapter"},"createdAt":"2026-09-20T10:00:00.000Z"}
"""#

@Suite("Deployed shape — GET /book/me/notifications pagination")
struct NotificationsPageContractTests {

    @Test("NotificationsResponse decodes nextCursor and hasMore from the deployed shape")
    func decodesNextCursorAndHasMore() throws {
        // route.ts:47-53, a page that is not the last one.
        let response = try decode(#"""
        {"notifications":[\#(deployedRow)],"unreadCount":7,"items":[\#(deployedRow)],"nextCursor":"eyJQSyI6InUxIiwiU0siOiJOT1RJRiM1MSJ9","hasMore":true}
        """#)

        #expect(response.nextCursor == "eyJQSyI6InUxIiwiU0siOiJOT1RJRiM1MSJ9")
        #expect(response.hasMore == true)
        #expect(response.unreadCount == 7)
        #expect(response.notifications.map(\.notificationId) == ["n-51"])
    }

    @Test("the last page decodes a null nextCursor and hasMore false")
    func decodesLastPage() throws {
        // route.ts:51-52: no LastEvaluatedKey → `nextCursor: null`, `hasMore: false`.
        let response = try decode(#"""
        {"notifications":[\#(deployedRow)],"unreadCount":0,"items":[\#(deployedRow)],"nextCursor":null,"hasMore":false}
        """#)

        #expect(response.nextCursor == nil)
        #expect(response.hasMore == false)
    }

    @Test("a body without the pagination keys offers only a page it can name")
    func bodyWithoutPaginationKeys() throws {
        // The pre-WS4-004 shape (the committed contract bundle's `notifications.get`
        // sample and the canned `Fixtures` inbox). The deployed route always sends
        // both keys; a body without them carries no cursor, so nothing after it is
        // reachable and `hasMore` cannot claim otherwise.
        let response = try decode(#"{"notifications":[\#(deployedRow)],"unreadCount":1}"#)

        #expect(response.nextCursor == nil)
        #expect(response.hasMore == false)
        #expect(response.notifications.count == 1)
    }

    @Test("a stored page keeps its cursor and hasMore through encode and decode")
    func storedPageRoundTrips() throws {
        let page = try decode(#"""
        {"notifications":[\#(deployedRow)],"unreadCount":7,"items":[],"nextCursor":"opaque-1","hasMore":true}
        """#)

        let stored = try JSONDecoder.chapterFlow.decode(
            NotificationsResponse.self,
            from: try JSONEncoder().encode(page)
        )

        #expect(stored.nextCursor == "opaque-1")
        #expect(stored.hasMore == true)
        #expect(stored.unreadCount == 7)
    }
}

// MARK: - Honest decoding of the always-sent row fields (W5-SYNC-RESILIENCE invariants 32-33)

@Suite("Deployed shape — notification rows: always-sent fields are required")
struct NotificationRowRequiredFieldTests {

    private static let fields = ["title", "body", "createdAt"]

    @Test("a row missing title, body or createdAt is dropped; the rest of the page survives", arguments: fields)
    func missingFieldDropsTheRow(_ field: String) throws {
        let intact = #"{"notificationId":"n-2","type":"badge_earned","title":"T","body":"B","readAt":null,"createdAt":"2026-09-20T10:00:00.000Z"}"#
        var broken: [String: Any] = [
            "notificationId": "n-1", "type": "badge_earned", "title": "T", "body": "B",
            "readAt": NSNull(), "createdAt": "2026-09-20T09:00:00.000Z",
        ]
        broken.removeValue(forKey: field)
        let brokenJSON = try #require(String(bytes: try JSONSerialization.data(withJSONObject: broken), encoding: .utf8))

        let response = try decode(#"""
        {"notifications":[\#(brokenJSON),\#(intact)],"unreadCount":2,"nextCursor":null,"hasMore":false}
        """#)

        // Never a row drawn with an empty title or an unknown date posing as "".
        #expect(response.notifications.map(\.notificationId) == ["n-2"])
    }

    @Test("a mistyped title, body or createdAt fails that row, not the page", arguments: fields)
    func mistypedFieldDropsTheRow(_ field: String) throws {
        var broken: [String: Any] = [
            "notificationId": "n-1", "type": "badge_earned", "title": "T", "body": "B",
            "readAt": NSNull(), "createdAt": "2026-09-20T09:00:00.000Z",
        ]
        broken[field] = 42
        let brokenJSON = try #require(String(bytes: try JSONSerialization.data(withJSONObject: broken), encoding: .utf8))

        let response = try decode(#"""
        {"notifications":[\#(brokenJSON),\#(deployedRow)],"unreadCount":2,"nextCursor":null,"hasMore":false}
        """#)

        #expect(response.notifications.map(\.notificationId) == ["n-51"])
    }

    @Test("an empty title the server sent is the server's value, kept as sent")
    func emptyTitleIsKept() throws {
        // `toNotificationItem` coerces a missing attribute to "" (notifications-repo.ts:200-215):
        // that is what the server holds, not a client fallback.
        let response = try decode(#"""
        {"notifications":[{"notificationId":"n-1","type":"badge_earned","title":"","body":"","readAt":null,"createdAt":"2026-09-20T09:00:00.000Z"}],"unreadCount":1,"nextCursor":null,"hasMore":false}
        """#)

        #expect(response.notifications.first?.title == "")
    }
}
