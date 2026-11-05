import Foundation

public extension Endpoints {

    /// `GET /book/me/settings` — returns the user's server-side settings,
    /// including the `notifications` block used by the Notification Settings screen.
    static func getSettings() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/settings", requiresAuth: true)
    }

    /// `PATCH /book/me/settings` — persists notification preference fields.
    ///
    /// Sends only the `notifications` sub-object so other setting fields are
    /// not disturbed. Uses the existing generic `updateSettings` factory.
    static func patchNotificationSettings<Body: Encodable & Sendable>(_ body: Body) throws -> Endpoint {
        try Endpoint(method: .patch, path: "/book/me/settings", body: body)
    }

    /// `GET /book/me/notifications` — one page of the user's in-app notification inbox.
    static func getNotifications(cursor: String? = nil) -> Endpoint {
        // No query asks for the first page at the server's default size; `cursor`
        // is the previous page's opaque `nextCursor`, sent back verbatim
        // (`me/notifications/route.ts:33-40`, `_lib/list-pagination-core.ts:35-56`).
        let query = cursor?.isEmpty == false ? [URLQueryItem(name: "cursor", value: cursor)] : []
        return Endpoint(method: .get, path: "/book/me/notifications", query: query, requiresAuth: true)
    }

    /// `POST /book/me/notifications/read-all` — marks all inbox notifications as read.
    static func postMarkAllNotificationsRead() -> Endpoint {
        Endpoint(method: .post, path: "/book/me/notifications/read-all", requiresAuth: true)
    }
}
