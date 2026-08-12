import XCTest

/// WP-JOURNEY-01 — the review half of the loop, exercised separately from the
/// read → quiz half, as the package requires.
///
/// The deck is served only to this journey (`CF_STUB_REVIEWS_DUE=1`), so making
/// the review loop real cannot change what any other test sees.
///
/// Every assertion is a state only reachable by grading: the answer face is not
/// on screen until the card is revealed, and the session counter cannot advance
/// unless a grade was recorded durably — `ReviewsModel.grade` advances only on a
/// `confirmed` or `pendingSync` receipt, never on a dropped write.
final class ReviewLoopJourneyTests: CFUITestCase {

    override var extraLaunchEnvironment: [String: String] {
        ["CF_STUB_REVIEWS_DUE": "1"]
    }

    private var robot: JourneyRobot { JourneyRobot(app: app) }

    func testReviewSessionGradesEveryDueCardToCompletion() {
        robot.waitForShell()
        robot.tap(app.tabBars.buttons["Reviews"], "the Reviews tab")

        // Populated: the hero is the server's due count, not a placeholder.
        robot.waitUntil("the due-card hero to load the server's count", timeout: 40) {
            self.app.otherElements["2 cards due today"].exists
                || self.app.staticTexts["2 cards due today"].exists
        }

        // The CTA names the deck it will actually ask, so this label is itself
        // evidence the server's count reached the control.
        robot.tap(
            app.buttons["Start a review session with 2 cards"],
            "the Start Review Session button"
        )

        robot.waitUntil("the review session to present its first card") {
            self.app.navigationBars["Review"].exists
                && self.progressLabel(done: 0, total: 2).exists
        }
        XCTAssertTrue(
            labelled("Question: Journey review one: what compounds?").exists,
            "The session must ask the first due card's question"
        )
        XCTAssertFalse(
            goodGradeButton.exists,
            "A card cannot be graded before it has been revealed"
        )

        gradeCurrentCard()

        // Advancing to card two is only reachable by a durably recorded grade:
        // `ReviewsModel.grade` advances on `confirmed`/`pendingSync` only.
        robot.waitUntil("the session to advance to the second card") {
            self.progressLabel(done: 1, total: 2).exists
                && self.labelled("Question: Journey review two: what is the 1% rule?").exists
        }

        gradeCurrentCard()

        robot.waitUntil("the session to reach its completion state", timeout: 40) {
            self.app.staticTexts["All caught up"].exists
                && self.app.staticTexts["Reviewed 2 cards"].exists
        }

        robot.tap(
            app.buttons["Finish and close the review session"],
            "the session's Done button"
        )
        robot.waitUntil("the session to close back to the Reviews hub") {
            !self.app.navigationBars["Review"].exists
                && self.app.navigationBars["Reviews"].exists
        }
    }

    // MARK: - Helpers

    /// Reveals the card and grades it Good, waiting on the states either side.
    ///
    /// The grade controls exist only on the revealed face, so their appearance
    /// is the proof that the reveal really happened.
    private func gradeCurrentCard() {
        robot.tap(app.buttons["Show the card's answer"], "the Show Answer button")
        robot.waitUntil("the revealed card to offer its grades") {
            self.goodGradeButton.exists && self.goodGradeButton.isHittable
        }
        robot.tap(goodGradeButton, "the Good grade button")
    }

    private var goodGradeButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Good —")).firstMatch
    }

    private func labelled(_ label: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label))
            .firstMatch
    }

    private func progressLabel(done: Int, total: Int) -> XCUIElement {
        labelled("Review progress: \(done) of \(total) cards reviewed")
    }
}
