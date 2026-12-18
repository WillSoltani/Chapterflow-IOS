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
///
/// **What the advance does and does not prove.** It proves durability, not
/// acceptance: `pendingSync` advances the session exactly like `confirmed`, so
/// a session that runs to completion says nothing about whether the server ever
/// took the grade. The acceptance half is asserted separately and last — after
/// the reader refreshes the hub, the app must be holding *no* grade of its own:
/// `ReviewsModel.pendingGradeCount` is recomputed from the outbox, and a grade
/// the server never acknowledged is still in it. That assertion is pinned by
/// ``ReviewGradeRefusedJourneyTests``, which drives the identical flow against a
/// route that refuses the POST and requires the surface to appear — so the
/// absence asserted here cannot pass by the surface simply not existing.
///
/// That pinning journey is the one journey that ends with grades the server
/// refused still journaled, so the two are kept apart on two axes rather than on
/// run order: `JourneyTestCase` resets the account's durable state at launch, so
/// no outbox residue survives into this journey, and the refusal journey grades
/// card ids of its own so it could not withhold a card from this deck even if it
/// did (`CFStubJourneyFixtures.reviewsDeckRefused`).
final class ReviewLoopJourneyTests: JourneyTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_REVIEWS_DUE": "1"]
    }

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

        // The acceptance half. The reader refreshes the hub, which recomputes
        // both counts from the outbox; a grade the server did not acknowledge is
        // still journaled and would be named here.
        robot.pullToRefresh()
        robot.waitUntil("the hub to report that no grade is still on this device", timeout: 40) {
            !ReviewSyncSurfaces.waitingToSync(in: self.app).exists
                && !ReviewSyncSurfaces.couldNotBeSent(in: self.app).exists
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

/// The app's own surfaces for "this grade has not left the device".
///
/// `ReviewsView` renders one badge for grades still queued and another for
/// grades that stopped retrying; `ReviewSessionView` renders the queued line on
/// the completion face. Both journeys below query them through here so the
/// green journey's absence assertion and the refused journey's presence
/// assertion are provably about the same elements.
///
/// Main-actor isolated: it hands back `XCUIElement` queries, which the SDK
/// isolates to the main actor.
@MainActor
enum ReviewSyncSurfaces {

    /// "N grades saved on this device, waiting to sync."
    static func waitingToSync(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "waiting to sync"))
            .firstMatch
    }

    /// "N grades could not be sent, still saved on this device." Matched on the
    /// fragment both the visible copy and the accessibility label share.
    static func couldNotBeSent(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "be sent"))
            .firstMatch
    }
}

/// WP-JOURNEY-01 — the same review loop against a server that refuses the grade.
///
/// This is what gives ``ReviewLoopJourneyTests``' closing assertion teeth. That
/// journey asserts the app is holding no grade of its own once the deck has been
/// worked; on its own, that assertion would also pass if the app never reported
/// a held grade at all. Here the grade POST answers 503 for every attempt, and
/// the app is required to say so — the surface exists, it is wired to the
/// outbox, and it distinguishes a grade the server took from one it did not.
///
/// It also pins the honest-state rule for this screen: the session still
/// advances (the grade IS durable), and the app must never present that as
/// synchronised.
/// It runs on a **deck of its own** (`CFStubJourneyFixtures.reviewsDeckRefused`)
/// for the same reason it is worth having: it is the one journey that ends with
/// work the server refused still on the device. Grading the accepted journey's
/// cards would leave rows that withhold those cards from that journey's deck and
/// change the count in its CTA — isolation by run order and drain timing, which
/// the WP rules out.
final class ReviewGradeRefusedJourneyTests: JourneyTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        [
            "CF_STUB_REVIEWS_DUE": "1",
            "CF_STUB_REVIEW_GRADE_REFUSED": "1",
        ]
    }

    func testAGradeTheServerRefusesIsReportedAsStillOnThisDevice() {
        robot.waitForShell()
        robot.tap(app.tabBars.buttons["Reviews"], "the Reviews tab")

        robot.tap(
            app.buttons["Start a review session with 2 cards"],
            "the Start Review Session button",
            timeout: 40
        )
        robot.waitUntil("the review session to present its first card") {
            self.app.navigationBars["Review"].exists
                && self.app.buttons["Show the card's answer"].exists
        }

        // This journey's own subjects reached the session — the proof that the
        // two review journeys cannot be grading each other's cards.
        XCTAssertTrue(
            app.descendants(matching: .any).matching(
                NSPredicate(
                    format: "label == %@",
                    "Question: Journey refused review one: what did the server not take?"
                )
            ).firstMatch.exists,
            "The refusal journey must be working its own deck, not the accepted journey's"
        )

        robot.tap(app.buttons["Show the card's answer"], "the Show Answer button")
        robot.tap(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Good —")).firstMatch,
            "the Good grade button"
        )

        // Durable, so the session moves on — that part is not the finding.
        robot.waitUntil("the session to advance past the refused grade") {
            self.app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "Review progress: 1 of 2 cards reviewed"))
                .firstMatch.exists
        }

        // And the app says the grade is still here. Without this, a green
        // "no grades waiting" assertion elsewhere would prove nothing.
        robot.waitUntil("the session to report the grade as not yet synchronised", timeout: 40) {
            ReviewSyncSurfaces.waitingToSync(in: self.app).exists
        }

        // Finish the deck and come back the same way the green journey does, so
        // its closing assertion is pinned on this exact sequence — same screen,
        // same refresh, opposite outcome.
        robot.tap(app.buttons["Show the card's answer"], "the Show Answer button")
        robot.tap(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Good —")).firstMatch,
            "the Good grade button"
        )
        robot.tap(
            app.buttons["Finish and close the review session"],
            "the session's Done button",
            timeout: 40
        )
        robot.waitUntil("the session to close back to the Reviews hub") {
            !self.app.navigationBars["Review"].exists
                && self.app.navigationBars["Reviews"].exists
        }

        robot.pullToRefresh()
        robot.waitUntil("the hub to name the grades still on this device", timeout: 40) {
            ReviewSyncSurfaces.waitingToSync(in: self.app).exists
                || ReviewSyncSurfaces.couldNotBeSent(in: self.app).exists
        }
    }
}
