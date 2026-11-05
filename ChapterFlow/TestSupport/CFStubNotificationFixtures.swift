#if DEBUG
import Foundation
import os

// swiftlint:disable line_length
/// Deployed-shape bodies for the hermetic `/book/me/settings` and
/// `/book/me/notifications` routes (W5-NOTIFY-PUSH, CR1-contract-decode-exhaustive-05, CL-097).
///
/// Provenance: the deployed backend `~/cf-wt/backend-ref` @ `ef6f6a7ee`.
///
/// - `app/app/api/book/me/settings/route.ts:81-91`: GET answers `{"settings": <object|null>,
///   "updatedAt": <iso|null>}`, and the notification preferences live at
///   `settings.notifications`. The block below is the W1-BE-PROFILE-PREFS brief's realistic
///   fixture (branch `w1/be-profile-prefs`), notifications block verbatim. It deliberately
///   carries no `settings.reading` and no `settings.privacy`: the old flat stub held neither
///   (it had no `settings` key at all), so SettingsFeature's reading preferences and analytics
///   participation read exactly what they read before, and no reader journey's local font or
///   tone preference is overwritten by a settings load.
/// - `app/app/api/book/me/notifications/route.ts:47-53`: GET answers `{notifications,
///   unreadCount, items, nextCursor, hasMore}`; `nextCursor` is `null` and `hasMore` `false`
///   on the last page. Rows are `toNotificationItem` (`_lib/notifications-repo.ts:200-215`),
///   newest first.
///
/// By default the inbox is empty in that deployed shape, so no journey that never asked for
/// notifications sees any. `CF_STUB_NOTIFICATIONS_PAGED=1` serves two pages: the first
/// without a `cursor` query, the second for `cursor=<pagedCursor>` (`CFStubRoutes.queryRoute`).
/// The second page repeats one row of the first, so a client that appended by position
/// rather than by `notificationId` would draw it twice.
nonisolated enum CFStubNotificationFixtures {

    /// The cursor the first page hands out. Opaque to the app, which sends it back verbatim.
    static let pagedCursor = "eyJQSyI6InVpdGVzdC11c2VyLTEyMyIsIlNLIjoiTk9USUYjMiJ9"

    static let settings = """
    {"settings":{"notifications":{"channels":{"push":true,"email":false},"readingReminderEnabled":true,"reminderTimeLocal":"20:00","reminderTimezone":"America/Toronto","streakReminderEnabled":true,"badgeCelebrationEnabled":true,"weeklyDigestEnabled":false,"quietHoursEnabled":true,"quietHoursStart":"22:00","quietHoursEnd":"08:00","marketingPush":false}},"updatedAt":"2026-01-01T00:00:00.000Z"}
    """

    /// The answers that depend on the query or on the attempt, or `nil` for the
    /// prefix table's answer:
    /// - `GET /book/me/notifications` with a query: ``inbox(query:)``.
    /// - `PATCH /book/me/settings` under `CF_STUB_SETTINGS_WRITE_FAILS_ONCE=1`: the
    ///   first write is a deployed-shape 500 (`_lib/http.ts` `bookErr`), so the
    ///   screen keeps the change "not yet synced" and offers Retry; every later
    ///   write is the route's 200 (`me/settings/route.ts:171-174`) carrying
    ///   `marketingPush: true`, the value the journey sends, so Retry confirms it.
    static func scripted(path: String, method: String, query: String?) -> (Int, String)? {
        if method == "GET", path == "/book/me/notifications", query != nil {
            return (200, inbox(query: query))
        }
        guard method == "PATCH", path == "/book/me/settings",
              ProcessInfo.processInfo.environment["CF_STUB_SETTINGS_WRITE_FAILS_ONCE"] == "1" else { return nil }
        let attempt = settingsWrites.withLock { count -> Int in
            count += 1
            return count
        }
        return attempt == 1 ? (500, settingsWriteFailure) : (200, settingsAfterAnnouncementsOn)
    }

    private static let settingsWrites = OSAllocatedUnfairLock(initialState: 0)

    private static let settingsWriteFailure = """
    {"error":{"code":"internal_error","message":"Stub settings write failed.","requestId":"req-uitest-500"}}
    """

    private static let settingsAfterAnnouncementsOn = settings.replacingOccurrences(
        of: #""marketingPush":false"#, with: #""marketingPush":true"#
    )

    /// The inbox body for a request with this query string.
    static func inbox(query: String?) -> String {
        guard ProcessInfo.processInfo.environment["CF_STUB_NOTIFICATIONS_PAGED"] == "1" else {
            return emptyInbox
        }
        let cursor = query
            .flatMap { URLComponents(string: "?" + $0)?.queryItems }?
            .first { $0.name == "cursor" }?.value
        return cursor == pagedCursor ? secondPage : firstPage
    }

    private static let emptyInbox = """
    {"notifications":[],"unreadCount":0,"items":[],"nextCursor":null,"hasMore":false}
    """

    private static let firstPage = """
    {"notifications":[\(row("n-3", "Badge earned", "You finished your first chapter.", "2026-09-22T10:00:00.000Z", read: false)),\(row("n-2", "Streak milestone", "Three days in a row.", "2026-09-21T10:00:00.000Z", read: true))],"unreadCount":2,"items":[],"nextCursor":"\(pagedCursor)","hasMore":true}
    """

    private static let secondPage = """
    {"notifications":[\(row("n-2", "Streak milestone", "Three days in a row.", "2026-09-21T10:00:00.000Z", read: true)),\(row("n-1", "Welcome to ChapterFlow", "Older notification from page two.", "2026-09-20T10:00:00.000Z", read: false))],"unreadCount":2,"items":[],"nextCursor":null,"hasMore":false}
    """

    private static func row(_ id: String, _ title: String, _ body: String, _ createdAt: String, read: Bool) -> String {
        let readAt = read ? "\"\(createdAt)\"" : "null"
        return #"{"userId":"uitest-user-123","notificationId":"\#(id)","type":"badge_earned","title":"\#(title)","body":"\#(body)","channel":"in_app","readAt":\#(readAt),"metadata":{},"createdAt":"\#(createdAt)"}"#
    }
}
// swiftlint:enable line_length
#endif
