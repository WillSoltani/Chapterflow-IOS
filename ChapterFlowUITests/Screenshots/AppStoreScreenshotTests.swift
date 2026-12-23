import XCTest

/// English at the default text size, for every capture.
private let captureLaunchArguments = [
    "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
]

/// The App Store listing images, in the order of `docs/appstore/screenshots/plan.json`.
///
/// Every test runs against the same library and reader (`CFStubListingRoutes`):
/// three works in the public domain, Meditations open at its third chapter.
final class AppStoreScreenshotTests: JourneyTestCase {
    private static let bookTitle = "Meditations"
    private static let chapterTitle = "Book III — Make Haste While Judgment Is Clear"
    private static let dueCards = 6
    private static let openingWords = "The cursor blinks under Statement of Facts"
    private static let firstQuestion = "A designer says she needs to make haste"
    private static let chosenAnswer = "Name the clear decision"

    override var journeyLaunchEnvironment: [String: String] { ["CF_STUB_LISTING": "1"] }

    override var extraLaunchArguments: [String] { captureLaunchArguments }

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment[TestEnv.appStoreScreenshots] == "1" else {
            throw XCTSkip("App Store screenshots require CF_APPSTORE_SCREENSHOTS=1")
        }
        XCUIDevice.shared.orientation = .portrait
        try await super.setUp()
    }

    /// The app keeps the library it was served. One more launch with the reset
    /// every journey asks for, and without the listing library, leaves nothing
    /// of it for the next test on this simulator.
    override func tearDown() async throws {
        if let app {
            app.terminate()
            app.launchEnvironment["CF_STUB_LISTING"] = nil
            app.launch()
        }
        try await super.tearDown()
    }

    func testHome() throws {
        robot.waitForShell()
        // The same number the review image shows.
        let due = element(app.descendants(matching: .any), containing: "\(Self.dueCards) reviews due")
        robot.waitUntil("Home's number of due reviews", timeout: 40) { due.exists }
        try screenshot.capture("01-home", anchoredBy: robot.bookCard(titled: Self.bookTitle))
    }

    func testBookDetail() throws {
        openBookDetail()
        try screenshot.capture("02-book-detail", anchoredBy: robot.detailPrimaryAction)
    }

    func testReader() throws {
        openReader()
        putControlsAway()
        try screenshot.capture("03-reader", anchoredBy: element(app.staticTexts, containing: Self.openingWords))
    }

    func testQuiz() throws {
        openReader()
        let takeQuiz = app.buttons["Take the quiz for this chapter"]
        robot.readForward(until: "the quiz at the end of the chapter") { takeQuiz.exists && takeQuiz.isHittable }
        // On iPad the page stays in sight around the quiz.
        putControlsAway()
        robot.tap(takeQuiz, "the quiz at the end of the chapter")
        let answer = element(app.buttons, containing: Self.chosenAnswer)
        robot.waitUntil("the first question", timeout: 40) {
            self.element(self.app.staticTexts, containing: Self.firstQuestion).exists && answer.isHittable
        }
        robot.tap(answer, "one answer")
        robot.waitUntil("the chosen answer, not yet submitted") {
            answer.label.hasSuffix(", selected") && self.app.buttons["Submit — 1 of 5 answered"].exists
        }
        try screenshot.capture("04-quiz", anchoredBy: answer)
    }

    func testReview() throws {
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Reviews"), "the Reviews tab")
        let start = app.buttons["Start a review session with \(Self.dueCards) cards"]
        try screenshot.capture("05-review", anchoredBy: start)
    }

    private var screenshot: ScreenshotRobot {
        ScreenshotRobot(app: app, journey: robot)
    }

    private func openBookDetail() {
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Library"), "the Library tab")
        let book = robot.bookCard(titled: Self.bookTitle)
        robot.waitUntil("the book to appear in the Library") { book.exists && book.isHittable }
        robot.tap(book, "the \(Self.bookTitle) book card")
        robot.waitUntil("the book detail to load") {
            self.app.navigationBars[Self.bookTitle].exists && self.robot.detailPrimaryAction.exists
        }
    }

    private func openReader() {
        openBookDetail()
        robot.tap(robot.detailPrimaryAction, "the detail primary action")
        robot.waitUntil("the reader to load its chapter", timeout: 40) {
            self.app.staticTexts[Self.chapterTitle].exists && self.robot.positionScrubber.exists
        }
    }

    /// A tap beside the text hides the reader's controls. Focus mode would leave
    /// its own hint over the last lines.
    private func putControlsAway() {
        robot.tapPageLeadingEdge()
        robot.waitUntil("the reader's controls to leave the page") { !self.robot.isChromeVisible }
    }

    private func element(_ query: XCUIElementQuery, containing label: String) -> XCUIElement {
        query.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
    }
}

/// The picture App Review gets with each subscription: the purchase screen with
/// its benefits and both plans. It is not a listing screenshot, so it has a class
/// and a capture set of its own and is not in the listing plan.
///
/// The plans come from Apple's sandbox, so the simulator needs a network
/// connection. The test takes no picture unless both plans show the display name
/// and the price they have in the local StoreKit configuration.
final class AppReviewScreenshotTests: JourneyTestCase {
    private struct StoreKitConfiguration: Decodable {
        struct Group: Decodable { let subscriptions: [Plan] }
        struct Plan: Decodable { let displayPrice: String, recurringSubscriptionPeriod: String, localizations: [Localization] }
        struct Localization: Decodable { let displayName: String }
        let subscriptionGroups: [Group]
    }

    override var extraLaunchArguments: [String] { captureLaunchArguments }

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment[TestEnv.appStoreScreenshots] == "1" else {
            throw XCTSkip("The App Review image requires CF_APPSTORE_SCREENSHOTS=1")
        }
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
        try await super.setUp()
    }

    func testPurchaseScreen() throws {
        let plans = try configuredPlans()
        XCTAssertEqual(plans.count, 2)
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Settings"), "the Settings tab")
        let upgrade = app.buttons["settings-upgrade-to-pro"]
        robot.scrollUntilHittable(upgrade, "Settings' Upgrade to Pro row")
        robot.tap(upgrade, "Settings' Upgrade to Pro row")

        // Everything the reviewer has to see, on one screen without scrolling.
        let subscribe = button(containing: "Subscribe – $")
        let shown = [
            app.staticTexts["ChapterFlow Pro"],
            app.staticTexts["Read every book, with no free-book limit"],
            app.staticTexts["Listen to narrated chapters"],
            app.staticTexts["Ask up to 20 questions a day instead of 5"],
            subscribe,
            app.buttons["Restore previous purchases"],
        ] + plans.map(button(containing:))
        robot.waitUntil("the benefits, both plans and the purchase button", timeout: 40) {
            shown.allSatisfy { $0.exists && $0.isHittable }
        }
        XCTAssertEqual(XCUIDevice.shared.appearance, .light)
        try ScreenshotRobot(app: app, journey: robot).capture("paywall", anchoredBy: subscribe)
    }

    /// Both plans as they read themselves out: the display name, then the price
    /// ("ChapterFlow Pro Annual, $44.99 per year"). A plan that the store gives
    /// another name does not match.
    private func configuredPlans() throws -> [String] {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment[TestEnv.storeKitConfiguration])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let plans = try JSONDecoder().decode(StoreKitConfiguration.self, from: data).subscriptionGroups.flatMap(\.subscriptions)
        return try plans.map { plan in
            let name = try XCTUnwrap(plan.localizations.first?.displayName)
            return "\(name), $\(plan.displayPrice) per \(plan.recurringSubscriptionPeriod == "P1Y" ? "year" : "month")"
        }
    }

    private func button(containing label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
    }
}
