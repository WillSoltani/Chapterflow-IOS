import XCTest

final class AppStoreScreenshotTests: JourneyTestCase {
    override var journeyLaunchEnvironment: [String: String] {
        name.contains("testReview") ? ["CF_STUB_REVIEWS_DUE": "1"] : ["CF_STUB_BOOK_NOT_STARTED": "1"]
    }

    override var extraLaunchArguments: [String] {
        ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
         "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
    }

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

    func testQuiz() throws {
        openBookDetail()
        robot.startReading()
        let quizButton = app.buttons["Take the quiz for this chapter"]
        robot.readForward(until: "the chapter-end quiz action") {
            quizButton.exists && quizButton.isHittable
        }
        robot.tap(quizButton, "the chapter-end quiz action")
        try screenshot.capture("04-quiz", anchoredBy: app.buttons["You become approximately 37× better"])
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
