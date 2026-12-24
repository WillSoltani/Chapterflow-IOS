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

    // MARK: - A goal change does not hold the app idle

    /// W4-WIDGETS-INTENTS (the ENGAGE-02 handoff, invariant 14). A SMOKE BOUND,
    /// not the pin for reload rationing. A goal change used to end in
    /// `WidgetCenter.reloadAllTimelines()`, and preamble §9 records a reload once
    /// holding XCUI's app-idle wait for about 60 s on the simulator. This journey
    /// only bounds the steps after a goal change (the screen stating the new
    /// goal, and the way back to the profile) at 20 s.
    ///
    /// It does NOT tell a rationed writer from an unrationed one: the wave-4 red
    /// team restored a reload on every flush and on the goal write, and this
    /// journey still passed in about 12 s (iPhone 17 Pro, iOS 26.5, hermetic
    /// launch), so the stall does not reproduce here. The pin for rationing is
    /// the Persistence suite `SharedStateWriterReloadTests`
    /// (`foregroundGoalChangeRequestsNoReload`,
    /// `burstOfPublishesRequestsAtMostOneReload`), which fails when the reload is
    /// restored.
    func testGoalChangeDoesNotHoldTheAppIdle() {
        let steps = ProfileEngagementSteps(app: app, robot: robot)
        steps.openProfile()
        steps.openDailyGoal()
        let adjust = steps.labelled("Adjust your daily reading goal, currently 10 minutes")
        robot.reveal(adjust, "the Adjust Daily Goal button")
        robot.tap(adjust, "the Adjust Daily Goal button")
        let wheel = app.pickerWheels.firstMatch
        robot.waitUntil("the goal picker") { wheel.exists }
        wheel.adjust(toPickerWheelValue: "20 min")
        robot.tap(app.buttons["Save"], "the goal picker's Save button")

        let changed = Date()
        let bound: TimeInterval = 20
        robot.waitUntil("the screen to state the new goal", timeout: bound) {
            steps.labelled("Adjust your daily reading goal, currently 20 minutes").exists
        }
        robot.tap(app.navigationBars["Today's Goal"].buttons.firstMatch, "the back button", timeout: bound)
        robot.waitUntil("the profile to come back", timeout: bound) {
            self.app.navigationBars["Profile"].exists
        }
        let elapsed = Date().timeIntervalSince(changed)
        XCTAssertLessThan(
            elapsed, bound,
            "The steps after a goal change took \(Int(elapsed)) s, over the \(Int(bound)) s smoke bound"
        )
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

// MARK: - W2-SURFACES: every engagement surface, reached

/// CL-044 / CL-057 / CL-108 — every OD-07 surface opens from a real entry point
/// and shows what the deployed-shape stub sent (`CFStubRoutes`, engagement block).
///
/// RED PROOF at `fcb766b`: Profile offered only Streak and Today's Goal,
/// `chapterflow://progress/tier` parsed to `.unknown`, `ReaderModel.onReflect`
/// was never assigned (no Reflect at the chapter end) and Home had no Today
/// lane. Each journey asserts content only the destination screen, loaded from
/// its route, can produce.
final class EngagementSurfacesJourneyTests: JourneyTestCase {

    /// One earned badge (named by the catalog; the first load treats it as
    /// already seen, so nothing celebrates) and a due deck for the Today lane.
    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_BADGE_EARNED": "1", "CF_STUB_REVIEWS_DUE": "1"]
    }

    func testEveryEngagementSurfaceOpensFromProfile() {
        let steps = ProfileEngagementSteps(app: app, robot: robot)
        steps.openProfile()

        // Badges: named from the catalog, never the raw id `first-chapter`.
        openEntry("badges", expecting: "Achievements")
        robot.waitUntil("the earned badge, named", timeout: 20) { self.anyLabel(containing: "First Chapter").exists }
        XCTAssertFalse(anyLabel(containing: "first-chapter").exists, "A badge must never be named by its raw id")
        goBack(from: "Achievements")

        // Tier: the server's per-metric progress toward its nextTier.
        openEntry("tier", expecting: "Tier")
        robot.waitUntil("the server's next tier", timeout: 20) { self.app.staticTexts["Working toward Analyst"].exists }
        goBack(from: "Tier")

        // Insight Points: the balance and ledger load. The stubs serve no config
        // flags, so the cosmetics shop is hidden (V2-16: drawn only on an
        // explicit served `shop: true`, OD-35 under OD-19).
        openEntry("insightPoints", expecting: "Insight Points")
        robot.waitUntil("the loaded balance", timeout: 20) { self.anyLabel(containing: "Balance").exists }
        XCTAssertFalse(app.buttons["Shop"].exists, "The cosmetics shop must be hidden under the default flags")
        XCTAssertFalse(anyLabel(containing: "Obsidian").exists, "No shop item may be drawn under the default flags")
        goBack(from: "Insight Points")

        // Journeys: the list, then that journey's detail.
        openEntry("journeys", expecting: "Journeys")
        let journey = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Habits That Stick")).firstMatch
        robot.waitUntil("the listed journey", timeout: 20) { journey.exists }
        robot.tap(journey, "the Habits That Stick journey")
        robot.waitUntil("the journey's detail", timeout: 20) { self.app.navigationBars["Habits That Stick"].exists }
        goBack(from: "Habits That Stick")
        goBack(from: "Journeys")

        // The running event, listed because the server says it is running.
        openEntry("seasonalEvent", expecting: "Events")
        robot.waitUntil("the running event", timeout: 20) { self.anyLabel(containing: "Autumn Sprint").exists }
        goBack(from: "Events")

        // Commitments: the server's own plan text.
        openEntry("commitments", expecting: "Commitments")
        robot.waitUntil("the server's commitment", timeout: 20) {
            self.anyLabel(containing: "If I pour my coffee, then I read one page.").exists
        }
    }

    func testProgressTierLinkOpensTier() {
        robot.waitForShell()
        app.open(URL(string: "chapterflow://progress/tier")!)
        robot.waitUntil("chapterflow://progress/tier to open Tier", timeout: 30) {
            self.app.navigationBars["Tier"].exists && self.app.staticTexts["Working toward Analyst"].exists
        }
    }

    func testChapterEndReflectOpensScenariosAndCommitmentForThatChapter() {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()
        let reflect = app.buttons["Write a reflection on this chapter"]
        robot.readForward(until: "the chapter-end Reflect CTA") { reflect.exists }
        robot.tap(reflect, "the chapter-end Reflect CTA")

        robot.waitUntil("the Apply sheet for this chapter", timeout: 30) {
            self.app.navigationBars["Apply this chapter"].exists
        }
        // Chapter 1's own scenarios (only that chapter's route is stubbed), the
        // community rows behind a working Report, and "make a commitment" —
        // chapter 1 has no active commitment (the stub's is for chapter 2).
        robot.waitUntil("this chapter's scenarios and the commitment offer", timeout: 20) {
            self.anyLabel(containing: "Shoes by the door").exists
                && self.app.buttons["chapterApply.makeCommitment"].exists
        }
        XCTAssertTrue(anyLabel(containing: "Scenarios from other readers").exists)
        // The reader cover passes the session's reflections builder (WAVE_PLAN
        // wiring[2], CL-114), so a signed-in reader's sheet draws the part, built
        // for this chapter: chapter 1's stubbed examples are empty, so it offers
        // no composer and says so.
        robot.waitUntil("this chapter's reflections part", timeout: 20) {
            self.anyLabel(containing: "Reflections are private to your account.").exists
                && self.anyLabel(containing: "This chapter has no examples to reflect on.").exists
        }
    }

    func testHomeTodayLaneOpensTheDueReviewSession() {
        robot.waitForShell()
        let due = app.descendants(matching: .any)["home-today-reviews"]
        robot.waitUntil("the Today lane's due reviews", timeout: 30) { due.exists && due.isHittable }
        robot.tap(due, "the Today lane's due reviews")
        robot.waitUntil("the review session to present its first card", timeout: 30) {
            self.app.navigationBars["Review"].exists
                && self.anyLabel(containing: "Journey review one: what compounds?").exists
        }
    }

    /// Home's cards and headings on one grid: the three Today cards share a top
    /// and a height, and every section heading starts where "Today" starts.
    func testHomeTodayCardsAndSectionHeadingsLineUp() {
        robot.waitForShell()
        let cards = ["home-today-reviews", "home-today-goal", "home-today-streak"]
            .map { app.descendants(matching: .any)[$0] }
        robot.waitUntil("the three Today cards", timeout: 30) { cards.allSatisfy(\.exists) }
        let frames = cards.map(\.frame)
        for frame in frames.dropFirst() {
            XCTAssertEqual(frame.minY, frames[0].minY, accuracy: 0.5, "a Today card starts lower than the first")
            XCTAssertEqual(frame.height, frames[0].height, accuracy: 0.5, "the Today cards differ in height")
        }

        let edge = app.staticTexts["Today"].firstMatch.frame.minX
        let discover = app.staticTexts["Discover"].firstMatch
        for _ in 0..<6 where !discover.exists { app.swipeUp() }
        XCTAssertTrue(discover.exists, "Home shows its Discover section")
        XCTAssertEqual(discover.frame.minX, edge, accuracy: 0.5, "Discover is indented further than Today")
    }

    // MARK: Support

    private func anyLabel(containing text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// Scrolls the profile until the entry is tappable, opens it, and waits for its screen.
    private func openEntry(_ id: String, expecting title: String) {
        let entry = app.descendants(matching: .any)["profile.entry.\(id)"]
        robot.waitUntil("the \(id) entry on the profile", timeout: 30) { entry.exists }
        for _ in 0..<6 where !entry.isHittable {
            app.swipeUp()
        }
        robot.tap(entry, "the \(id) entry on the profile")
        robot.waitUntil("the \(title) screen", timeout: 30) { self.app.navigationBars[title].exists }
    }

    private func goBack(from title: String) {
        robot.tap(app.navigationBars[title].buttons.firstMatch, "the back button on \(title)")
        robot.waitUntil("\(title) to close", timeout: 20) { !self.app.navigationBars[title].exists }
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
