import XCTest

/// W1-SOCIAL-CONTRACT — the Profile tab's social surfaces, end to end against
/// the hermetic stub's DEPLOYED shapes (`CFStubRoutes`: `/book/me/profile`,
/// `/book/me/pairs`, `/book/me/pairs/invite`).
///
/// - Target M (OD-11; CL-066, CR2-third-party-extensions-policy-01,
///   CR1-thin-feature-correctness-04): the loaded Profile offers no gift
///   redemption, gift sending or referral action.
/// - Target O (OD-20; CL-033): creating a partner invite asks for pairing
///   consent first. Decline shows no code; I Agree shows the code the server
///   sent.
/// - V1-02 / V1-05 (OD-33): a partner who hid their streak reads as hidden on
///   the partners list and on pair detail (``ProfilePartnerHiddenJourneyTests``).
final class ProfileSocialJourneyTests: JourneyTestCase {

    /// The `inviteCode` the stub's `POST /book/me/pairs/invite` answers with.
    static let stubInviteCode = "STUB2345"

    // MARK: - M: no gift or referral action

    func testProfileOffersNoGiftOrReferralActions() {
        let steps = ProfileSocialSteps(app: app, robot: robot)
        steps.openLoadedProfile()

        // The rows the removed actions sat among are on screen, so their absence
        // is measured on a rendered list, not on a screen that has not drawn yet.
        XCTAssertTrue(steps.labelled("Reading Partners").exists, "the social rows are drawn")
        XCTAssertTrue(steps.labelled("Privacy Settings").exists, "the social rows are drawn")

        for removed in ["Redeem Gift Code", "Gift Pro to a Friend", "Invite Friends"] {
            XCTAssertFalse(
                steps.labelled(removed).exists,
                "The Profile must not offer \"\(removed)\" (OD-11)"
            )
            XCTAssertFalse(
                app.staticTexts[removed].exists,
                "The Profile must not show \"\(removed)\" (OD-11)"
            )
        }
    }

    // MARK: - O: consent before any invite code

    func testInviteShowsConsentBeforeAnyCode() {
        let steps = ProfileSocialSteps(app: app, robot: robot)
        steps.openLoadedProfile()
        robot.tap(steps.labelled("Reading Partners"), "the Reading Partners row")
        robot.waitUntil("the partners list", timeout: 30) {
            self.app.navigationBars["Reading Partners"].exists
        }
        robot.tap(steps.labelled("Invite a reading partner"), "the invite button")

        // The consent sheet comes first, and no code is on screen behind it.
        robot.waitUntil("the pairing consent sheet", timeout: 30) {
            self.app.navigationBars["Reading Partner Request"].exists
        }
        XCTAssertFalse(
            steps.labelled(Self.stubInviteCode).exists,
            "No invite code may exist before the reader agrees"
        )

        // Decline sends nothing: no code, and the way back to consent is offered.
        // The answer buttons sit below the sheet's explanation and Code of Conduct.
        steps.reveal(app.buttons["Decline"], "Decline on the consent sheet")
        robot.tap(app.buttons["Decline"], "Decline on the consent sheet")
        robot.waitUntil("the invite screen offering to create a code", timeout: 20) {
            self.app.buttons["Create Invite Code"].exists
                && !self.app.navigationBars["Reading Partner Request"].exists
        }
        XCTAssertFalse(
            steps.labelled(Self.stubInviteCode).exists,
            "Declining must not show an invite code"
        )

        // Asking again presents consent again; I Agree shows the server's code.
        robot.tap(app.buttons["Create Invite Code"], "Create Invite Code")
        robot.waitUntil("the pairing consent sheet again", timeout: 20) {
            self.app.navigationBars["Reading Partner Request"].exists
        }
        steps.reveal(steps.labelled("Agree and start pairing"), "I Agree on the consent sheet")
        robot.tap(steps.labelled("Agree and start pairing"), "I Agree on the consent sheet")
        robot.waitUntil("the invite code the server sent", timeout: 30) {
            steps.labelled(Self.stubInviteCode).exists
        }
    }
}

// MARK: - V1-02 / V1-05: a hidden streak reads as hidden

/// WAVE_PLAN integration note 2: the pairs response (V1-02, `w2/be-web-legal`)
/// and the iOS partner views (V1-05, `w2/social-surfaces`) must agree, so a
/// partner who turned off their streak and books toggles is shown as hidden.
///
/// `CF_STUB_PARTNER_HIDDEN=1` serves one active pair in the V1-02 shape with
/// `visibility {showStreak:false, showBooksFinished:false}` and null figures
/// (`CFStubJourneyFixtures.pairsPartnerHidden`). Each figure must read "Hidden
/// by your partner": never 0, and never the unknown "not available", which
/// would mean the app ignored the partner's setting.
final class ProfilePartnerHiddenJourneyTests: JourneyTestCase {

    /// The partner `displayName` the stub's pairs body carries.
    static let partnerName = "Sam Rivera"

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_PARTNER_HIDDEN": "1"]
    }

    func testPartnerWithHiddenStreakReadsHiddenOnListAndDetail() {
        let steps = ProfileSocialSteps(app: app, robot: robot)
        let name = Self.partnerName
        steps.openLoadedProfile()
        robot.tap(steps.labelled("Reading Partners"), "the Reading Partners row")
        robot.waitUntil("the partners list", timeout: 30) {
            self.app.navigationBars["Reading Partners"].exists
        }

        // The list row states the streak as the partner's choice.
        let row = steps.labelled("\(name), streak: Hidden by your partner, Active")
        robot.waitUntil("the partner row stating a hidden streak", timeout: 30) {
            row.exists
        }
        for wrong in ["\(name), streak 0, Active", "\(name), streak not available, Active"] {
            XCTAssertFalse(steps.labelled(wrong).exists, "The row must not read \"\(wrong)\"")
        }

        // Pair detail states every hidden figure as hidden too.
        robot.tap(row, "the partner row")
        robot.waitUntil("the pair detail screen", timeout: 30) {
            self.app.navigationBars[name].exists
        }
        for figure in ["Streak", "Reading", "Last active"] {
            robot.waitUntil("the \(figure) card stating it is hidden", timeout: 20) {
                steps.labelled("Hidden by your partner \(figure)").exists
            }
            XCTAssertFalse(
                steps.labelled("\(figure): not available").exists,
                "A hidden \(figure) must not read as unknown"
            )
            XCTAssertFalse(steps.labelled("0 \(figure)").exists, "A hidden \(figure) must not read as 0")
        }
    }
}

// MARK: - W5-REFLECT-CAPTURE: reflection AI feedback behind OD-09 consent

/// V2-14, red-team G. Added here as an extension of the class in
/// `CentralLoopJourneyTests.swift` (that file is at the 600-line limit), so the
/// journeys keep the `SocialSurfacesJourneyTests` ids and run in its
/// `CF_STUB_SOCIAL_SURFACES=1` world: an examples-bearing chapter 1, and
/// reflections `GET`/`POST` whose read-back carries `exampleId` and no
/// `feedbackText`. The feedback route answers with the deployed stream
/// (`CFStubJourneyFixtures.reflectionFeedbackStream(for:method:)`, quoted from
/// `feedback/route.ts:165` and `:171`).
///
/// | Step | Assertion only reachable by doing it |
/// |---|---|
/// | Agree on Ask's disclosure | the Ask answer, so this account's consent is recorded |
/// | Save a reflection | the server-confirmed row the control belongs to |
/// | Get AI feedback | the route's `done` text marked complete, which only a client that reads the stream can show |
///
/// Without the Agree step the same saved row carries no control at all: the
/// absence is asserted on the element, after the row that would carry it exists.
extension SocialSurfacesJourneyTests {

    /// `CFStubJourneyFixtures.reflectionFeedbackText`: the stream's `done.fullText`.
    static let feedbackText = "Coffee is a cue you already keep, so one page rides on it every morning."

    func testReflectionFeedbackStreamsWithConsent() {
        let steps = ProfileSocialSteps(app: app, robot: robot)

        // Consent first, through the real Ask disclosure in this launch.
        let ask = ReaderLoopAskSteps(app: app, robot: robot)
        ask.openAskFromDetail()
        ask.send("What does Clear say about small habits?")
        robot.waitUntil("the AI-processing disclosure on the first Ask") { ask.agree.exists }
        robot.tap(ask.agree, "Agree on the AI-processing disclosure")
        robot.waitUntil("the streamed answer after consent", timeout: 30) { ask.answer.exists }
        robot.tap(app.navigationBars["Ask the Book"].buttons["Done"], "Done on the Ask sheet")
        robot.waitUntil("the Ask sheet to close") { !self.app.descendants(matching: .any)["ask-input"].exists }

        robot.startReading()
        saveReflectionFromChapterEnd(steps)

        let request = app.buttons["reflection.feedback.request"]
        steps.reveal(request, "the reflection's Get AI feedback control")
        // What tapping sends is drawn inside the control, never beside it: beside it,
        // VoiceOver would stop on the sentence and read it again as the hint.
        let sends = NSPredicate(format: "label == %@", "Sends this reflection to ChapterFlow's AI processor.")
        XCTAssertEqual(request.staticTexts.matching(sends).count, 1)
        XCTAssertEqual(app.staticTexts.matching(sends).count, 1)
        robot.tap(request, "Get AI feedback (reflection.feedback.request)")

        let complete = app.descendants(matching: .any)["reflection.feedback.complete"]
        robot.waitUntil("the streamed feedback, completed by the route's done event", timeout: 30) {
            complete.exists && complete.label.contains(Self.feedbackText)
        }
        XCTAssertFalse(app.descendants(matching: .any)["reflection.feedback.incomplete"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["reflection.feedback.arriving"].exists)
        XCTAssertFalse(request.exists, "Complete feedback offers no second request")
    }

    func testReflectionFeedbackAbsentWithoutConsent() {
        let steps = ProfileSocialSteps(app: app, robot: robot)
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()
        let saved = saveReflectionFromChapterEnd(steps)

        // The saved row the control would sit under exists; the control does not.
        let request = app.descendants(matching: .any)["reflection.feedback.request"]
        XCTAssertTrue(saved.exists)
        XCTAssertFalse(request.exists, "Without consent no feedback control may be drawn")
        XCTAssertFalse(steps.labelled("Get AI feedback on this reflection").exists)

        // The server's read-back in a new sheet: still no control.
        robot.tap(app.navigationBars["Apply this chapter"].buttons["Done"], "Done on the chapter sheet")
        robot.waitUntil("the chapter sheet to close") { !self.app.navigationBars["Apply this chapter"].exists }
        robot.tap(app.buttons["Write a reflection on this chapter"], "the chapter-end Reflect action again")
        robot.waitUntil("the chapter sheet again", timeout: 30) { self.app.navigationBars["Apply this chapter"].exists }
        steps.reveal(saved, "the saved reflection")
        robot.waitUntil("the saved reflection read back from the server", timeout: 30) { saved.exists }
        XCTAssertFalse(request.exists, "Without consent the read-back row carries no feedback control")
        XCTAssertFalse(app.descendants(matching: .any)["reflection.feedback.complete"].exists)
    }

    /// From an open reader: the chapter-end Reflect action, then the example's
    /// first reflection typed and saved. Returns the row once it reads Saved.
    @discardableResult
    private func saveReflectionFromChapterEnd(_ steps: ProfileSocialSteps) -> XCUIElement {
        let reflect = app.buttons["Write a reflection on this chapter"]
        robot.readForward(until: "the chapter-end Reflect action") { reflect.exists }
        robot.tap(reflect, "the chapter-end Reflect action")
        robot.waitUntil("the chapter sheet", timeout: 30) { self.app.navigationBars["Apply this chapter"].exists }

        let write = steps.labelled("Write a reflection")
        steps.reveal(write, "the example's Write a reflection button")
        robot.tap(write, "Write a reflection")
        let editor = app.textViews["Your reflection"]
        robot.tap(editor, "the reflection editor")
        editor.typeText(Self.reflectionText)
        let save = steps.labelled("Save reflection")
        steps.reveal(save, "Save reflection")
        robot.tap(save, "Save reflection")

        let saved = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Saved", Self.reflectionText))
            .firstMatch
        robot.waitUntil("the reflection to read Saved", timeout: 30) { saved.exists }
        return saved
    }
}

// MARK: - Steps

@MainActor
struct ProfileSocialSteps {
    let app: XCUIApplication
    let robot: JourneyRobot

    /// Opens the Profile tab and waits for the stub's profile body: the
    /// deployed `/book/me/profile` names this reader "Journey Reader".
    func openLoadedProfile() {
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Profile"), "the Profile tab")
        robot.waitUntil("the profile to load the server's display name", timeout: 40) {
            self.app.staticTexts["Journey Reader"].exists
        }
    }

    /// Scrolls the frontmost screen up, a few swipes at most, until `element`
    /// can be tapped. The tap that follows still fails if it never can.
    func reveal(_ element: XCUIElement, _ description: String) {
        for _ in 0..<4 where !(element.exists && element.isHittable) {
            guard robot.checkBudget("scrolling to \(description)") else { return }
            app.swipeUp()
        }
    }

    func labelled(_ label: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label))
            .firstMatch
    }
}
