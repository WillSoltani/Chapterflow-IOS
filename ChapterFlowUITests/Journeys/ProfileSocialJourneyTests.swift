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
