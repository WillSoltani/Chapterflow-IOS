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
    /// The padding inside an answer's row, and above the Submit button.
    private static let padding: CGFloat = 16
    private static let openingWords = "The cursor blinks under Statement of Facts"
    private static let closingWords = "Make haste by choosing judgment now"
    private static let firstQuestion = "A designer says she needs to make haste"
    /// The start of one answer to each of the five questions, in their order.
    private static let chosenAnswers = [
        "Name the clear decision", "Delete the evasive shots", "Book the assessment",
        "Judge by the flesh", "Close the tabs and draft",
    ]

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
        // The book's card in Continue Reading. Its row in Discover names the
        // author and can lie under the tab bar.
        let card = app.buttons
            .matching(NSPredicate(format: "label BEGINSWITH %@", "\(Self.bookTitle), chapter "))
            .firstMatch
        try screenshot.capture("01-home", anchoredBy: card)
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
        putControlsAway()
        if UIDevice.current.userInterfaceIdiom == .pad { showWholeLinesAtTheChapterEnd() }
        robot.tap(takeQuiz, "the quiz at the end of the chapter")
        let question = element(app.staticTexts, containing: Self.firstQuestion)
        robot.waitUntil("the first question", timeout: 40) { question.exists && question.isHittable }
        let top = question.frame.minY
        for (index, answer) in Self.chosenAnswers.enumerated() {
            choose(answer, answeredBefore: index)
        }

        // Back to the first question, with every answer chosen and nothing submitted.
        for _ in 0..<8 where question.frame.minY < top - 1 { scrollQuiz(by: top - question.frame.minY + Self.padding) }
        let answer = element(app.buttons, containing: Self.chosenAnswers[0])
        robot.waitUntil("the first question, its chosen answer and an active Submit button") {
            abs(question.frame.minY - top) <= 1 && answer.label.hasSuffix(", selected")
                && self.app.buttons["Submit Quiz"].isEnabled
        }
        moveCutTextAboveTheSubmitArea()
        try screenshot.capture("04-quiz", anchoredBy: answer)
    }

    /// On iPad the page stays in sight around the quiz. At its very end the top edge
    /// cuts a quotation. 122 points before the end that edge falls in the space above
    /// the quotation, and the quiz covers no half line.
    private func showWholeLinesAtTheChapterEnd() {
        app.swipeUp()
        let lastText = element(app.descendants(matching: .any), containing: Self.closingWords)
        robot.waitUntil("the chapter's closing words") { lastText.exists }
        app.swipeUp()
        let target = lastText.frame.minY + 122
        for _ in 0..<3 where abs(target - lastText.frame.minY) > 4 {
            app.swipeUp()
            // The page starts to move 18 points into the drag.
            drag(from: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), by: 140)
        }
        XCTAssertEqual(lastText.frame.minY, target, accuracy: 25, "a line of text is cut at the top of the page")
    }

    /// The submit area's edge can fall on a line of the next question. Its row moves
    /// up until the edge falls between two rows.
    private func moveCutTextAboveTheSubmitArea() {
        let page = quizPage
        let edge = app.buttons["Submit Quiz"].frame.minY - Self.padding
        func cutText() -> CGRect? {
            let rows = page.buttons.allElementsBoundByIndex.map { $0.frame.insetBy(dx: 0, dy: Self.padding) }
            return (rows + page.staticTexts.allElementsBoundByIndex.map(\.frame)).first { $0.minY < edge && $0.maxY > edge }
        }
        for _ in 0..<3 {
            guard let cut = cutText() else { return }
            scrollQuiz(by: edge - cut.maxY - 2 * Self.padding)
        }
        XCTAssertNil(cutText(), "a line of text is cut at the submit area's edge")
    }

    /// Scrolls until the whole answer is above the submit area, then chooses it.
    private func choose(_ text: String, answeredBefore count: Int) {
        let answer = element(app.buttons, containing: text)
        let submit = app.buttons["Submit — \(count) of \(Self.chosenAnswers.count) answered"]
        let submitArea = app.staticTexts["\(count) of \(Self.chosenAnswers.count) questions answered"]
        robot.waitUntil("\(count) answers to be recorded") { submit.exists && submitArea.exists }
        for _ in 0..<8 where answer.frame.maxY >= submitArea.frame.minY - Self.padding {
            scrollQuiz(by: submitArea.frame.minY - answer.frame.maxY - 3 * Self.padding)
        }
        robot.tap(answer, "the answer \"\(text)\"")
        robot.waitUntil("the answer \"\(text)\" to be chosen") { answer.label.hasSuffix(", selected") }
    }

    private var quizPage: XCUIElement {
        app.scrollViews.containing(NSPredicate(format: "label CONTAINS %@", Self.firstQuestion)).firstMatch
    }

    /// Drags beside the cards, at most half of the page at a time.
    private func scrollQuiz(by distance: CGFloat) {
        let page = quizPage
        let limit = page.frame.height / 2
        let middle = page.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
        drag(from: middle.withOffset(CGVector(dx: Self.padding / 2, dy: 0)), by: max(-limit, min(limit, distance)))
    }

    /// A slow drag around `middle` that holds before it lets go, so the page stops
    /// where the drag ends: a quick one throws it on by several questions.
    private func drag(from middle: XCUICoordinate, by distance: CGFloat) {
        middle.withOffset(CGVector(dx: 0, dy: -distance / 2)).press(
            forDuration: 0.1,
            thenDragTo: middle.withOffset(CGVector(dx: 0, dy: distance / 2)),
            withVelocity: .slow,
            thenHoldForDuration: 0.5
        )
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
