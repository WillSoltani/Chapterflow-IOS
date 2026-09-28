import XCTest

/// WP-ENGAGE-02 — the two engagement screens the Profile tab reaches.
///
/// RED PROOF at base `1c31268`: `StreakView` and `DailyGoalView` were fully
/// built and mounted nowhere. No route in the app pushed either one, so a
/// reader could not open the streak heatmap or the daily-goal ring at all —
/// and `EngagementRepository` had no production constructor, so even if a route
/// had existed there was nothing to load into them.
///
/// Each journey asserts on DESTINATION CONTENT that only the real screen,
/// loaded from the real repository against the DEPLOYED response shapes
/// (`CFStubRoutes`: `/book/me/streak`, `/book/me/dashboard`), can produce: the
/// streak screen states the server's `currentStreak` and `longestStreak`
/// together in one label, and the daily-goal screen states the minutes the
/// server recorded in `readingDays` against this account's goal. A tab that
/// merely changed, or a screen that pushed empty, fails here.
///
/// None of them depends on the social profile's body: the Streak and Today's
/// Goal entries are drawn in every profile phase (invariant 15), and
/// ``ProfileEngagementFailureJourneyTests`` proves it with a profile
/// that fails to load.
final class ProfileEngagementJourneyTests: JourneyTestCase {

    // MARK: - Profile → Streak

    func testProfileStreakEntryOpensTheStreakScreenWithTheServersStreak() {
        let steps = ProfileEngagementSteps(app: app, robot: robot)
        steps.openProfile()
        steps.openStreakAndExpectTheServersStreak()
    }

    // MARK: - Profile → Daily goal

    /// Target Q (CR1-ungated-branch-review-10 / -01). The stub serves the
    /// deployed aggregate with ONE `readingDays` row, keyed to the current UTC
    /// day, of 720000 ms. The screen must state 12 minutes for that day; the
    /// canonical `{dashboard:{todayReadingMinutes:12}}` body this replaces
    /// carries no `readingDays`, so the same journey fails against it.
    func testProfileDailyGoalRowOpensTodaysGoalWithMeasuredMinutes() {
        let steps = ProfileEngagementSteps(app: app, robot: robot)
        steps.openProfile()
        steps.openDailyGoal()
        steps.expectTwelveRecordedMinutesForTheServersDay()
        XCTAssertTrue(
            app.staticTexts["Days are counted in UTC."].exists
                || ProfileEngagementSteps.deviceZoneIsUTC(at: Date()),
            "Bars keyed by UTC day must say so when the device is not on UTC"
        )
    }

    // MARK: - Both routes are reachable in one session

    func testBothEngagementScreensAreReachableFromTheProfileTab() {
        let steps = ProfileEngagementSteps(app: app, robot: robot)
        steps.openProfile()

        robot.tap(steps.streakEntry, "the Streak entry on the profile")
        robot.waitUntil("the streak screen") { self.app.navigationBars["Streak"].exists }
        robot.tap(app.navigationBars["Streak"].buttons.firstMatch, "the back button")

        robot.waitUntil("the profile to come back") {
            self.app.navigationBars["Profile"].exists
        }

        robot.tap(steps.dailyGoalEntry, "the Today's Goal entry on the profile")
        robot.waitUntil("the daily-goal screen") {
            self.app.navigationBars["Today's Goal"].exists
        }
    }
}

/// CR1-ungated-branch-review-07 (target G): the social profile fails to load
/// (`CF_STUB_PROFILE_FAILS=1`: `/book/me/profile` and `/book/me/badges`
/// answer 503), and both engagement screens are still reachable from the
/// profile's error screen, each loading its server truth.
final class ProfileEngagementFailureJourneyTests: JourneyTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_PROFILE_FAILS": "1"]
    }

    func testEngagementEntriesAreReachableWhenTheProfileFailsToLoad() {
        let steps = ProfileEngagementSteps(app: app, robot: robot)
        steps.openProfile()

        // The profile really failed: its error screen is up, and no profile
        // body (the stub's "Journey Reader") ever arrived.
        robot.waitUntil("the profile's error screen", timeout: 40) {
            self.app.buttons["Try Again"].exists
        }
        XCTAssertFalse(
            app.staticTexts["Journey Reader"].exists,
            "The failing launch must not have loaded a profile"
        )

        steps.openStreakAndExpectTheServersStreak()
        robot.tap(app.navigationBars["Streak"].buttons.firstMatch, "the back button")
        robot.waitUntil("the profile's error screen to come back") {
            self.app.buttons["Try Again"].exists
        }

        steps.openDailyGoal()
        steps.expectTwelveRecordedMinutesForTheServersDay()
    }
}

/// Invariant 2: a reader who turned reading history off
/// (`CF_STUB_READING_HISTORY_OFF=1`: `settings.privacy.saveReadingHistory`
/// false, `readingDays` `[]`, `me/dashboard/route.ts:124-140`). The server
/// refused to record minutes, so the screen says they are unknown — never "0
/// of 10", never a day of "no reading".
final class ProfileEngagementHistoryOffJourneyTests: JourneyTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_READING_HISTORY_OFF": "1"]
    }

    func testDailyGoalSaysMinutesAreUnknownWhenReadingHistoryIsOff() {
        let steps = ProfileEngagementSteps(app: app, robot: robot)
        steps.openProfile()
        steps.openDailyGoal()

        robot.waitUntil("the goal screen to say today's minutes are unknown", timeout: 20) {
            steps.labelled("Today's reading: not available. Goal: 10 minutes.").exists
        }
        XCTAssertTrue(
            app.staticTexts["Reading history is off, so reading minutes aren't recorded."].exists,
            "The screen must say WHY it has no number"
        )
        XCTAssertFalse(
            app.staticTexts["of 10 min"].exists,
            "An unknown day must not be drawn as a count against the goal"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label ENDSWITH %@", ": no reading"))
                .firstMatch.exists,
            "A withheld week must not be drawn as days of no reading"
        )
    }
}

// MARK: - Steps

/// The steps the three journey classes share.
@MainActor
struct ProfileEngagementSteps {
    let app: XCUIApplication
    let robot: JourneyRobot

    /// The goal the account-scoped store starts at.
    static let defaultGoalMinutes = 10
    /// The stubbed `readingDays` row: 720000 ms, stated as whole minutes.
    static let recordedMinutes = 12

    var streakEntry: XCUIElement { app.buttons["Streak"] }
    var dailyGoalEntry: XCUIElement { app.buttons["Today's Goal"] }

    /// Opens the Profile tab and waits for the entries — not for a profile
    /// body, which these screens do not depend on.
    func openProfile() {
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Profile"), "the Profile tab")
        robot.waitUntil("the Profile tab to offer its Streak and Today's Goal entries", timeout: 40) {
            self.streakEntry.exists && self.dailyGoalEntry.exists
        }
    }

    func openStreakAndExpectTheServersStreak() {
        robot.tap(streakEntry, "the Streak entry on the profile")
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

    func openDailyGoal() {
        robot.tap(dailyGoalEntry, "the Today's Goal entry on the profile")
        robot.waitUntil("the daily-goal screen to load", timeout: 40) {
            self.app.navigationBars["Today's Goal"].exists
        }
    }

    /// The recorded minutes, asserted the way the app must state them at ANY
    /// hour (invariant 3, `ReadingDayClock`):
    ///
    /// - the week's bar for the server's current day (UTC) states 12 minutes,
    ///   goal met, labelled with that UTC date — at every hour;
    /// - the ring states "12 of 10" only while the device's date IS that UTC
    ///   day; otherwise the server's today is not the reader's today, and the
    ///   ring must say it does not know rather than show another day's total.
    ///
    /// Both expectations are computed when checked, and also at the start, so a
    /// run that straddles UTC midnight accepts either side of it.
    func expectTwelveRecordedMinutesForTheServersDay() {
        let start = Date()
        robot.waitUntil("the week to state the server's 12 minutes for its current day", timeout: 20) {
            [start, Date()].contains { self.labelled(Self.serverDayBarLabel(at: $0)).exists }
        }
        robot.waitUntil("the ring to state today's minutes, or that the server's day is not today", timeout: 20) {
            [start, Date()].contains { self.labelled(Self.ringLabel(at: $0)).exists }
        }
    }

    func labelled(_ label: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label))
            .firstMatch
    }

    // MARK: Expected labels

    static let utc = TimeZone(identifier: "UTC") ?? .gmt

    /// The bar's label for the UTC day containing `instant`: the app labels
    /// server days in UTC (`DailyGoalDay.accessibilityLabel`).
    static func serverDayBarLabel(at instant: Date) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = utc
        return "\(instant.formatted(style)): \(recordedMinutes) minutes, goal met"
    }

    /// The ring's label at `instant`, in this simulator's zone (the app's).
    static func ringLabel(at instant: Date) -> String {
        guard deviceDayIsServerDay(at: instant) else {
            return "Today's reading: not available. Goal: \(defaultGoalMinutes) minutes."
        }
        return "Today's reading: \(recordedMinutes) of \(defaultGoalMinutes) minutes. "
            + "100 percent complete. Daily goal complete."
    }

    static func deviceDayIsServerDay(at instant: Date) -> Bool {
        dayKey(instant, in: .current) == dayKey(instant, in: utc)
    }

    static func deviceZoneIsUTC(at instant: Date) -> Bool {
        TimeZone.current.secondsFromGMT(for: instant) == 0
    }

    private static func dayKey(_ instant: Date, in zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: instant)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
