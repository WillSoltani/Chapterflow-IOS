import XCTest

/// WP-ENGAGE-02 — the two engagement screens the Profile tab now reaches.
///
/// RED PROOF at base `1c31268`: `StreakView` and `DailyGoalView` were fully
/// built and mounted nowhere. No route in the app pushed either one, so a
/// reader could not open the streak heatmap or the daily-goal ring at all —
/// and `EngagementRepository` had no production constructor, so even if a route
/// had existed there was nothing to load into them.
///
/// Each journey asserts on DESTINATION CONTENT that only the real screen,
/// loaded from the real repository, can produce: the streak screen states the
/// server's `currentStreak` and `longestStreak` together in one label, and the
/// daily-goal screen states today's server-confirmed minutes against this
/// account's goal. A tab that merely changed, or a screen that pushed empty,
/// fails here.
final class ProfileEngagementJourneyTests: JourneyTestCase {

    // MARK: - Profile → Streak

    func testProfileStreakStatOpensTheStreakScreenWithTheServersStreak() {
        openProfile()

        // The stat is the affordance. Its accessibility label is the reader's
        // only clue that it goes anywhere, so the journey uses exactly that.
        robot.tap(streakStat, "the Streak stat on the profile")

        robot.waitUntil("the streak screen to load the server's streak", timeout: 40) {
            self.app.navigationBars["Streak"].exists
        }

        // Server truth, stated together: `/book/me/streak` answers
        // currentStreak 3, longestStreak 7. A screen that pushed with nothing
        // loaded cannot produce this label.
        XCTAssertTrue(
            labelled("Current streak: 3 days. Best: 7 days.").waitForExistence(timeout: 20),
            "The streak screen must state the streak the server confirmed"
        )
        XCTAssertTrue(
            app.staticTexts["day streak"].exists,
            "The streak hero must be on screen, not a skeleton"
        )
    }

    // MARK: - Profile → Daily goal

    func testProfileDailyGoalRowOpensTodaysGoalWithMeasuredMinutes() {
        openProfile()

        robot.tap(dailyGoalRow, "the Today's Goal row on the profile")

        robot.waitUntil("the daily-goal screen to load", timeout: 40) {
            self.app.navigationBars["Today's Goal"].exists
        }

        // `/book/me/dashboard` answers todayReadingMinutes 12; the goal is this
        // account's own store, which starts at the 10-minute default tier. A
        // bounded wait rather than a bare assertion, so a mismatch fails with
        // what was actually on screen.
        robot.waitUntil("the goal screen to state this account's measured minutes", timeout: 20) {
            self.labelled(
                "Today's reading: 12 of 10 minutes. 100 percent complete. Daily goal complete."
            ).exists
        }
        XCTAssertTrue(
            app.staticTexts["of 10 min"].exists,
            "The ring must render the account's goal, not a placeholder"
        )
    }

    // MARK: - Both routes are reachable in one session

    func testBothEngagementScreensAreReachableFromTheProfileTab() {
        openProfile()

        robot.tap(streakStat, "the Streak stat on the profile")
        robot.waitUntil("the streak screen") { self.app.navigationBars["Streak"].exists }
        robot.tap(app.navigationBars["Streak"].buttons.firstMatch, "the back button")

        robot.waitUntil("the profile to come back") {
            self.app.navigationBars["Profile"].exists
        }

        robot.tap(dailyGoalRow, "the Today's Goal row on the profile")
        robot.waitUntil("the daily-goal screen") {
            self.app.navigationBars["Today's Goal"].exists
        }
    }

    // MARK: - Steps

    private func openProfile() {
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Profile"), "the Profile tab")
        // The profile must actually LOAD: the affordances live in the loaded
        // state, so an error screen would make every tap below vacuous.
        robot.waitUntil("the profile to load this account", timeout: 40) {
            self.app.staticTexts["Journey Reader"].exists
        }
    }

    private var streakStat: XCUIElement {
        app.buttons["Streak: 3 days"]
    }

    private var dailyGoalRow: XCUIElement {
        app.buttons["Today's Goal"]
    }

    private func labelled(_ label: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label))
            .firstMatch
    }
}
