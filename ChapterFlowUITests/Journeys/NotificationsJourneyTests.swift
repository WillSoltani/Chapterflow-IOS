import XCTest

/// W5-NOTIFY-PUSH — Notification Settings shows what the server stores
/// (CR1-contract-decode-exhaustive-05), and the inbox pages to its end (CL-097).
///
/// The stub serves `GET /book/me/settings` in the deployed shape
/// (`me/settings/route.ts:81-91`), preferences nested under
/// `settings.notifications` (`CFStubNotificationFixtures.settings`). Every switch
/// asserted here holds the opposite of what an absent key means
/// (`channels.push`, `readingReminderEnabled` and `quietHoursEnabled` absent are
/// off, `weeklyDigestEnabled` absent is on), so a client that decoded the old
/// top-level `notifications` block, or seeded defaults, draws every one of them
/// the other way and fails here.
final class NotificationsJourneyTests: JourneyTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_NOTIFICATIONS_PAGED": "1", "CF_STUB_SETTINGS_WRITE_FAILS_ONCE": "1"]
    }

    // MARK: - Notification Settings read settings.notifications (CR1-05)

    func testNotificationSettingsShowTheServersNestedValues() {
        robot.waitForShell()
        robot.openNotificationPreferences()

        let expected = [
            "Push notifications on",
            "Daily reading reminder on",
            "Weekly digest off",
            "Quiet hours on",
        ]
        for label in expected {
            let toggle = robot.preferenceSwitch(label)
            robot.scrollUntilHittable(toggle, "the \"\(label)\" switch")
            XCTAssertTrue(toggle.exists, "Notification Settings must draw \"\(label)\" from settings.notifications")
        }
        // The promotional opt-in is off because the server says false, never on.
        let announcements = robot.preferenceSwitch("Announcement pushes off")
        robot.scrollUntilHittable(announcements, "the announcement pushes switch")
        XCTAssertTrue(announcements.exists)
    }

    // MARK: - A switch writes, and Retry re-sends what did not sync (CL-042, OD-14)

    /// `CF_STUB_SETTINGS_WRITE_FAILS_ONCE=1` (set for this whole class; no other
    /// journey here writes settings) answers the first `PATCH /book/me/settings`
    /// with a 500 and every later one with the route's 200 carrying
    /// `marketingPush: true`. Turning Announcement pushes on must show it on and
    /// "not yet synced" with Retry; Retry must re-send it, and the server's
    /// confirmation clears the notice. A switch whose setter did nothing stays
    /// off; a Retry that did nothing leaves the notice and its button on screen.
    func testAnnouncementSwitchWritesAndRetrySyncsIt() {
        robot.waitForShell()
        robot.openNotificationPreferences()

        let off = robot.preferenceSwitch("Announcement pushes off")
        robot.scrollUntilHittable(off, "the announcement pushes switch")
        robot.flip(off, "the announcement pushes switch")
        robot.waitUntil("the switch to read on", timeout: 30) {
            self.robot.preferenceSwitch("Announcement pushes on").exists
        }

        // The failed write keeps the change on this device, says so at the top
        // of the screen, and offers Retry there.
        let notSynced = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "not yet synced"))
            .firstMatch
        let retry = app.buttons["Retry syncing notification settings"]
        robot.scrollDownUntilHittable(retry, "the Retry control of the not-yet-synced notice")
        XCTAssertTrue(notSynced.exists, "a write the server did not confirm must say it is not yet synced")
        robot.tap(retry, "Retry")

        robot.waitUntil("the server's confirmation to clear the notice", timeout: 30) {
            !retry.exists && !notSynced.exists
        }
        let on = robot.preferenceSwitch("Announcement pushes on")
        robot.scrollUntilHittable(on, "the confirmed announcement pushes switch")
        XCTAssertTrue(on.exists, "the confirmed value must stay on")
    }

    // MARK: - The inbox reaches every row the server holds (CL-097)

    /// `CF_STUB_NOTIFICATIONS_PAGED=1` (set for this whole class; it changes only
    /// the inbox) serves the deployed `GET /book/me/notifications` shape
    /// (`notifications/route.ts:47-53`) in two pages: the first with
    /// `hasMore: true` and a `nextCursor`, the second only for
    /// `cursor=<nextCursor>`, ending with `hasMore: false`. Page two repeats one
    /// row of page one. The journey must reach page two's own row through Load
    /// More, draw the repeated row once, and offer no Load More after the last
    /// page. A client that ignored `nextCursor`/`hasMore` never shows Load More,
    /// and the page-two row is unreachable.
    func testLoadMoreReachesTheSecondPageAndStopsAtTheEnd() {
        robot.waitForShell()
        robot.openNotificationInbox()

        robot.waitUntil("the first page's rows", timeout: 30) {
            self.robot.inboxRow(titled: "Badge earned").exists
        }
        XCTAssertFalse(
            robot.inboxRow(titled: "Welcome to ChapterFlow").exists,
            "page two's row must not be on screen before Load More"
        )

        let loadMore = robot.inboxLoadMore
        robot.scrollUntilHittable(loadMore, "the Load More control")
        robot.tap(loadMore, "Load More")

        let pageTwoRow = robot.inboxRow(titled: "Welcome to ChapterFlow")
        robot.scrollUntilHittable(pageTwoRow, "page two's row")
        XCTAssertTrue(pageTwoRow.exists, "Load More must reach the second page")

        // The row both pages carry is drawn once. Each row is one button whose
        // combined label holds its title (`NotificationRowView`); counting any
        // element would also count the cell that wraps it.
        let repeated = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Streak milestone"))
        robot.waitUntil("the repeated row to be drawn once") { repeated.count == 1 }
        XCTAssertEqual(repeated.count, 1, "the row both pages carry must be drawn exactly once")

        // hasMore is false on the last page: nothing more is offered.
        robot.waitUntil("Load More to be gone after the last page") { !loadMore.exists }
    }
}
