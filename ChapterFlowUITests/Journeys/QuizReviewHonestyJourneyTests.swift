import XCTest

/// W3-QUIZ-REVIEW — the quiz and review sessions say only what is true, driven
/// end to end against the hermetic server.
///
/// | Test | What only the fix makes reachable |
/// |---|---|
/// | cooldown (A) | a countdown label that changes, and Try Again enabling itself with no tap |
/// | swipe while grading (C) | the graded result, on the same sheet, after a swipe during "Grading…" |
/// | AX5 last choice (E) | the last answer clear of the submit area, and the tap selecting it |
/// | more due (M) | "More cards are due" after a full page, and the remaining card behind Keep Reviewing |
/// | reopen in cooldown | the server's recorded score on a reopened quiz, after a swipe dismissed the result |
///
/// Each test turns on only its own knobs (`CFStubQuizReviewRoutes`,
/// `CF_STUB_QUIZ_SUBMIT_DELAY_MS` in `CFStubURLProtocol`), all off by default,
/// so no other journey's server changes. The knobs are chosen per test from the
/// test's own name, because a launch is per test and one class holds them all.
final class QuizReviewHonestyJourneyTests: JourneyTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        switch scenario {
        case .cooldown:
            return ["CF_STUB_BOOK_NOT_STARTED": "1", "CF_STUB_QUIZ_FAILS": "1"]
        case .reopenDuringCooldown:
            // Long enough that the reopen lands inside the cooldown, as a reader
            // who closes and reopens at once does against the deployed 60 s.
            return [
                "CF_STUB_BOOK_NOT_STARTED": "1",
                "CF_STUB_QUIZ_FAILS": "1",
                "CF_STUB_QUIZ_COOLDOWN_SECONDS": "60",
            ]
        case .swipeWhileGrading:
            return [
                "CF_STUB_BOOK_NOT_STARTED": "1",
                "CF_STUB_QUIZ_SUBMIT_DELAY_MS": String(Self.gradingDelayMilliseconds),
            ]
        case .largestType:
            return ["CF_STUB_BOOK_NOT_STARTED": "1"]
        case .moreDue:
            return ["CF_STUB_REVIEWS_DUE": "1", "CF_STUB_REVIEWS_HAS_MORE": "1"]
        }
    }

    override var extraLaunchArguments: [String] {
        scenario == .largestType
            ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            : []
    }

    /// How long the hermetic server holds the grade. If the swipe in (C) is ever
    /// measured landing after it, raise this; never loosen the assertion.
    /// GitHub run 49878997560 measured the swipe finishing 5.04 s after submit
    /// against 4.0 s, so this holds 8 s (pinned by test_ci_quiz_grading_window.py).
    private static let gradingDelayMilliseconds = 8000

    // MARK: - A. The cooldown ticks and the gate opens by itself

    func testFailedQuizCooldownTicksAndTryAgainEnablesItself() {
        openTheChapterQuiz()
        answerAndSubmit(firstChoice: Self.q1Wrong, secondChoice: Self.q2Right)

        robot.waitUntil("the server's failing grade", timeout: 20) {
            self.failedSummary.exists
        }
        let banner = cooldownBanner
        robot.waitUntil("the cooldown countdown") { banner.exists }
        let firstReading = banner.label
        XCTAssertFalse(
            retryControl.isEnabled,
            "Try Again must stay disabled while the server's cooldown runs (read \(firstReading))"
        )

        // The value moves on its own: the countdown is read from the clock at
        // each tick, not handed to the banner once.
        robot.waitUntil("the countdown to move from \"\(firstReading)\"", timeout: 4) {
            banner.exists && banner.label != firstReading
        }

        // No tap, no reload, no state change in between: the gate opens when the
        // eligible instant passes. The stub's cooldown is 5 s from grading.
        let tryAgain = app.buttons["Try again"]
        robot.waitUntil("Try Again to enable itself when the cooldown ends", timeout: 10) {
            tryAgain.exists && tryAgain.isEnabled
        }
        XCTAssertFalse(banner.exists, "No countdown may remain once the gate is open")

        // And it does what it says: the server's next attempt, ready to answer.
        robot.tap(tryAgain, "the enabled Try Again button")
        robot.waitUntil("a fresh, unanswered attempt", timeout: 20) {
            self.app.buttons["Submit — 0 of 2 answered"].exists
        }
    }

    // MARK: - C. A swipe cannot take the screen away while the server grades

    func testSwipeDuringGradingKeepsTheQuizAndShowsTheGrade() {
        openTheChapterQuiz()
        let submittedAt = answerAndSubmit(firstChoice: Self.q1Right, secondChoice: Self.q2Right)

        robot.waitUntil("the quiz to say it is grading", timeout: 10) {
            self.gradingIndicator.exists
        }
        swipeTheQuizSheetDown()
        let swipeDone = Date()

        // The server cannot have answered before `submittedAt + delay`, so a swipe
        // finished earlier than that was a swipe during grading.
        let delay = TimeInterval(Self.gradingDelayMilliseconds) / 1000
        XCTAssertLessThan(
            swipeDone.timeIntervalSince(submittedAt),
            delay,
            "The swipe finished after the grade could have landed: raise gradingDelayMilliseconds"
        )

        let summary = labelled("Quiz passed. Score: 100 percent. 2 of 2 correct. Next chapter unlocked")
        robot.waitUntil("the graded result on the same sheet", timeout: 20) {
            summary.exists && self.quizNavigationBar.exists
        }
    }

    // MARK: - E. The last choice can be reached and chosen at AX5

    func testLastChoiceIsTappableAtAccessibilityXXXL() {
        openTheChapterQuiz()

        chooseClearOfTheSubmitArea(Self.q1Right)
        chooseClearOfTheSubmitArea(Self.q2Last)

        let submit = app.buttons["Submit Quiz"]
        robot.waitUntil("Submit Quiz to enable once the last choice is recorded") {
            submit.exists && submit.isEnabled
        }
    }

    // MARK: - M. A full page with more due is never "All caught up"

    func testReviewPageWithMoreDueNeverSaysAllCaughtUp() {
        robot.waitForShell()
        robot.tap(app.tabBars.buttons["Reviews"], "the Reviews tab")

        // The server sent 20 cards and `hasMore: true`, so 20 is a floor.
        robot.waitUntil("the hub to show the page as a lower bound", timeout: 40) {
            self.labelled("At least 20 cards due today").exists
        }
        XCTAssertFalse(
            labelled("20 cards due today").exists,
            "A page the server said more follow must not read as the exact total"
        )

        robot.tap(app.buttons["Start a review session with 20 cards"], "the Start Review Session button")
        robot.waitUntil("the session to ask the first due card") {
            self.progress(done: 0, total: 20).exists
                && self.labelled("Question: More-due review 1: what is still due?").exists
        }
        for done in 1...20 {
            gradeTheCardOnScreen()
            if done < 20 {
                robot.waitUntil("the session to advance to card \(done + 1) of 20") {
                    self.progress(done: done, total: 20).exists
                }
            }
        }

        robot.waitUntil("the end of the page to say that more are due", timeout: 40) {
            self.app.staticTexts["More cards are due"].exists
                && self.app.staticTexts["Reviewed 20 cards"].exists
        }
        XCTAssertFalse(
            app.staticTexts["All caught up"].exists,
            "The server reported more due cards; the session must not say All caught up"
        )

        // Keep Reviewing reaches the card the first page could not carry.
        robot.tap(app.buttons["Keep reviewing the cards still due"], "the Keep Reviewing button")
        robot.waitUntil("the session to ask the remaining due card", timeout: 40) {
            self.labelled("Question: More-due review 21: what is still due?").exists
        }
        gradeTheCardOnScreen()

        // Now the server has said nothing more is due.
        robot.waitUntil("the session to finish caught up", timeout: 40) {
            self.app.staticTexts["All caught up"].exists
                && self.app.staticTexts["Reviewed 21 cards"].exists
        }
    }

    // MARK: - Reopening during the cooldown shows the server's record

    func testReopeningDuringTheCooldownShowsTheServerRecordedScore() {
        openTheChapterQuiz()
        answerAndSubmit(firstChoice: Self.q1Wrong, secondChoice: Self.q2Right)
        robot.waitUntil("the server's failing grade", timeout: 20) {
            self.failedSummary.exists
        }

        // Outside grading the sheet dismisses as it always has.
        swipeTheQuizSheetDown()
        robot.waitUntil("the quiz sheet to close", timeout: 20) {
            !self.quizNavigationBar.exists && self.quizCTA.exists
        }

        robot.tap(quizCTA, "the chapter-end quiz CTA, again")
        let recorded = app.descendants(matching: .any)["quiz.recordedAttempt"]
        robot.waitUntil("the reopened quiz to show the score the server recorded", timeout: 40) {
            recorded.exists
                && recorded.label == "Recorded by the server: 50 percent, 1 of 2 correct, not passed"
        }
    }
}

// MARK: - This journey's own robot

private extension QuizReviewHonestyJourneyTests {

    enum Scenario {
        case cooldown, reopenDuringCooldown, swipeWhileGrading, largestType, moreDue
    }

    /// The knobs a test launches with, read from its own name.
    var scenario: Scenario {
        if name.contains("testSwipeDuringGrading") { return .swipeWhileGrading }
        if name.contains("testLastChoiceIsTappable") { return .largestType }
        if name.contains("testReviewPageWithMoreDue") { return .moreDue }
        if name.contains("testReopeningDuringTheCooldown") { return .reopenDuringCooldown }
        return .cooldown
    }

    static let q1Right = "You become approximately 37× better"
    static let q1Wrong = "You improve by 365%"
    static let q2Right = "The aggregation of marginal gains"
    static let q2Last = "Kaizen"

    var quizCTA: XCUIElement { app.buttons["Take the quiz for this chapter"] }
    var quizNavigationBar: XCUIElement { app.navigationBars["Chapter 1 Quiz"] }

    var failedSummary: XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Quiz not passed. Score: 50 percent. 1 of 2 correct"))
            .firstMatch
    }

    /// The countdown banner: one element, not a button.
    var cooldownBanner: XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label BEGINSWITH %@ AND elementType != %@",
                "Retry available in",
                NSNumber(value: XCUIElement.ElementType.button.rawValue)
            ))
            .firstMatch
    }

    /// The Try Again button under either of its names.
    var retryControl: XCUIElement {
        app.buttons
            .matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", "Try again", "Retry available in"))
            .firstMatch
    }

    var gradingIndicator: XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR label == %@", "Grading…", "Submitting your answers for grading"))
            .firstMatch
    }

    func labelled(_ label: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label))
            .firstMatch
    }

    func progress(done: Int, total: Int) -> XCUIElement {
        labelled("Review progress: \(done) of \(total) cards reviewed")
    }

    /// Catalog → Detail → Reader → read to the chapter end → the quiz, loaded.
    func openTheChapterQuiz() {
        robot.waitForShell()
        robot.openBookFromCatalog()
        revealDetailPrimaryAction()
        robot.startReading()
        if scenario == .largestType {
            flingToTheChapterEnd()
        } else {
            robot.readForward(until: "the chapter-end quiz CTA") {
                self.quizCTA.exists && self.quizCTA.isHittable
            }
        }
        robot.tap(quizCTA, "the chapter-end quiz CTA")
        robot.waitUntil("the quiz to load its questions", timeout: 40) {
            self.quizNavigationBar.exists && self.app.buttons[Self.q1Right].exists
        }
    }

    /// Focus mode clears the chrome so flings land on the chapter text at AX5.
    /// Reach the scroll boundary before revealing the reader's measured progress.
    func flingToTheChapterEnd() {
        robot.tap(app.buttons["Enter focus mode"], "the reader's Enter focus mode control")
        robot.waitUntil("the reader's controls to leave the page") { !self.robot.isChromeVisible }

        let lastBlock = robot.chapterBlock(JourneyRobot.lastChapterBlock)
        let viewport = app.frame
        func visibleLastBlockTop() -> CGFloat? {
            guard lastBlock.exists else { return nil }
            let frame = lastBlock.frame
            guard !frame.isEmpty, viewport.contains(frame) else { return nil }
            return frame.minY.rounded()
        }

        // At AX5 the accessibility frame includes the safe-area inset.
        // A fully visible last block that stops moving identifies the scroll boundary.
        var topBeforeLastFling: CGFloat?
        var blockTop = visibleLastBlockTop()
        var flings = 0
        while flings < Self.flingCeiling, topBeforeLastFling == nil || blockTop != topBeforeLastFling {
            guard robot.checkBudget("flinging towards the chapter end") else { return }
            topBeforeLastFling = blockTop
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
            flings += 1
            blockTop = visibleLastBlockTop()
        }
        guard robot.waitUntil(
            "the last block to stay in place after \(flings) flings (ceiling \(Self.flingCeiling))",
            timeout: 8,
            { topBeforeLastFling != nil && visibleLastBlockTop() == topBeforeLastFling }
        ) else { return }

        robot.tap(robot.immersionExitControl, "Show reader controls")
        guard robot.waitUntil("the position control to show the chapter-end quiz threshold", {
            self.robot.positionScrubber.exists && self.robot.positionPercent >= 85
        }) else { return }
        robot.waitUntil("the chapter-end quiz CTA with the controls back") {
            self.quizCTA.exists && self.quizCTA.isHittable
        }
    }

    /// Far above what the ~25-block fixture chapter needs at AX5; it only stops
    /// a reader that never reaches its end from looping.
    static let flingCeiling = 60

    /// At AX5 Book Detail is taller than the screen, so its primary action can
    /// start below the fold. Bounded, and it fails with how far it got.
    func revealDetailPrimaryAction() {
        robot.waitUntil("Book Detail's primary action to be laid out") {
            self.robot.detailPrimaryAction.exists
        }
        var scrolls = 0
        while !robot.detailPrimaryAction.isHittable, scrolls < 4 {
            guard robot.checkBudget("scrolling Book Detail to its primary action") else { return }
            app.scrollViews.firstMatch.swipeUp()
            scrolls += 1
        }
        robot.waitUntil("Book Detail's primary action to be reachable — not after \(scrolls) scrolls", timeout: 10) {
            self.robot.detailPrimaryAction.isHittable
        }
    }

    /// Answers both questions and taps Submit Quiz; returns the instant just
    /// before the tap, which no grade can precede.
    @discardableResult
    func answerAndSubmit(firstChoice: String, secondChoice: String) -> Date {
        robot.tap(app.buttons[firstChoice], "the choice \"\(firstChoice)\"")
        robot.waitUntil("the first answer to be recorded") {
            self.app.buttons["Submit — 1 of 2 answered"].exists
        }
        robot.tap(app.buttons[secondChoice], "the choice \"\(secondChoice)\"")
        let submit = app.buttons["Submit Quiz"]
        robot.waitUntil("Submit Quiz to become enabled once both are answered") {
            submit.exists && submit.isEnabled && submit.isHittable
        }
        let submittedAt = Date()
        submit.tap()
        return submittedAt
    }

    /// Drags the quiz sheet from its navigation bar to the bottom of the screen:
    /// the reader's swipe-to-dismiss.
    func swipeTheQuizSheetDown() {
        guard robot.checkBudget("swiping the quiz sheet down") else { return }
        let start = quizNavigationBar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
    }

    /// The top edge of the sticky submit area: its hint line when one is shown,
    /// else the submit button.
    var submitAreaTop: CGFloat? {
        let parts = [
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Submit")).firstMatch,
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label ENDSWITH %@", "questions answered"))
                .firstMatch,
        ].filter(\.exists)
        return parts.map(\.frame.minY).min()
    }

    /// Whether `choice` lies wholly between the navigation bar and the submit area.
    func isClearOfTheSubmitArea(_ choice: XCUIElement) -> Bool {
        guard choice.exists, choice.isHittable, let barTop = submitAreaTop else { return false }
        return choice.frame.minY >= quizNavigationBar.frame.maxY && choice.frame.maxY <= barTop
    }

    /// Scrolls the quiz until `text` is wholly between the navigation bar and the
    /// submit area, taps it, and requires the tap to have selected it.
    ///
    /// Each drag moves the content by the distance the choice is still out of
    /// place (an AX5 choice is taller than half the screen, so fixed steps
    /// overshoot), and holds at the end so no momentum carries it further. The
    /// drag runs in the page margin, so it can never select a choice itself.
    /// Bounded: it stops when a drag no longer moves the choice, and fails with
    /// where the choice came to rest.
    func chooseClearOfTheSubmitArea(_ text: String) {
        let choice = app.buttons[text]
        robot.waitUntil("the choice \"\(text)\" to be laid out") { choice.exists }
        var trail: [String] = []
        var lastFrame = CGRect.null
        var stalled = 0
        while !isClearOfTheSubmitArea(choice), stalled < 3, trail.count < 20 {
            guard robot.checkBudget("scrolling to \"\(text)\""), let barTop = submitAreaTop else { break }
            let top = quizNavigationBar.frame.maxY
            let frame = choice.frame
            let shift = frame.maxY > barTop ? frame.maxY - barTop + 16 : -(top - frame.minY + 16)
            let window = barTop - top - 32
            let travel = max(-window, min(window, shift))
            let startY = travel > 0 ? barTop - 16 : top + 16
            // In the page margin, outside every card: a slow press on a choice
            // can land as a tap and select it, which would answer for the test.
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: 8, dy: startY))
                .press(
                    forDuration: 0.1,
                    thenDragTo: origin.withOffset(CGVector(dx: 8, dy: startY - travel)),
                    withVelocity: .slow,
                    thenHoldForDuration: 0.3
                )
            trail.append("\(Int(frame.minY))…\(Int(frame.maxY)) bar \(Int(barTop))")
            let moved = choice.frame
            stalled = moved == lastFrame ? stalled + 1 : 0
            lastFrame = moved
        }
        robot.waitUntil(
            "\"\(text)\" to rest wholly between the navigation bar and the submit area — it rests at "
                + "\(choice.frame); drags (choice y-range, submit-area top): \(trail)",
            timeout: 5
        ) {
            self.isClearOfTheSubmitArea(choice)
        }
        choice.tap()
        let selected = app.buttons["\(text), selected"]
        robot.waitUntil("the tap to select \"\(text)\"") {
            selected.exists && selected.isSelected
        }
    }

    /// Reveals the card on screen and grades it Good, waiting on both faces.
    func gradeTheCardOnScreen() {
        robot.tap(app.buttons["Show the card's answer"], "the Show Answer button")
        let good = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Good —")).firstMatch
        robot.waitUntil("the revealed card to offer its grades") {
            good.exists && good.isHittable
        }
        robot.tap(good, "the Good grade button")
    }
}
