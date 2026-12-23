import XCTest

/// English at the default text size, for every capture.
private let captureLaunchArguments = [
    "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
]

final class AppStoreScreenshotTests: JourneyTestCase {
    override var journeyLaunchEnvironment: [String: String] {
        name.contains("testReview") ? ["CF_STUB_REVIEWS_DUE": "1"] : ["CF_STUB_BOOK_NOT_STARTED": "1"]
    }

    override var extraLaunchArguments: [String] { captureLaunchArguments }

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment[TestEnv.appStoreScreenshots] == "1" else {
            throw XCTSkip("App Store screenshots require CF_APPSTORE_SCREENSHOTS=1")
        }
        XCUIDevice.shared.orientation = .portrait
        try await super.setUp()
    }

    func testHome() throws {
        robot.waitForShell()
        try screenshot.capture("01-home", anchoredBy: robot.bookCard(titled: JourneyRobot.bookTitle))
    }

    func testBookDetail() throws {
        openBookDetail()
        try screenshot.capture("02-book-detail", anchoredBy: robot.detailPrimaryAction)
    }

    func testReview() throws {
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Reviews"), "the Reviews tab")
        let start = app.buttons["Start a review session with 2 cards"]
        try screenshot.capture("05-review", anchoredBy: start)
    }

    private var screenshot: ScreenshotRobot {
        ScreenshotRobot(app: app, journey: robot)
    }

    private func openBookDetail() {
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Library"), "the Library tab")
        let book = robot.bookCard(titled: JourneyRobot.bookTitle)
        robot.waitUntil("the book to appear in the Library") { book.exists && book.isHittable }
        robot.tap(book, "the Atomic Habits book card")
        robot.waitUntil("the book detail to load") {
            self.app.navigationBars[JourneyRobot.bookTitle].exists && self.robot.detailPrimaryAction.exists
        }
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
