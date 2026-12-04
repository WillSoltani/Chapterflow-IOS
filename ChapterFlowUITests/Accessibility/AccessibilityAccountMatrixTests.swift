import XCTest

/// W7-A11Y-REACH (CL-060) — the accessibility matrix for the account surfaces a
/// signed-in reader meets outside the reading loop: Settings, the Paywall it
/// presents, the Profile, and the pairing consent sheet with its Code of
/// Conduct step (OD-20, a wave-6 first-run surface).
///
/// Every surface is reached through the product's own controls, the way
/// `PurchaseFlowTests` (Settings → Upgrade to Pro) and `ProfileSocialJourneyTests`
/// (Profile → Reading Partners → Invite) reach them, and captured at the default
/// type size and at AX5.
final class AccessibilityAccountMatrixTests: AccessibilityMatrixTestCase {

    func testSettingsPaywallAndProfileAreCertified() {
        for size in AXTypeSize.allCases {
            pass(size) {
                robot.waitForShell()

                robot.tap(robot.primaryTabControl("Settings"), "the Settings tab")
                robot.waitUntil("the Settings screen", timeout: 30) {
                    self.app.navigationBars["Settings"].exists
                }
                certify("Settings")

                let upgrade = app.buttons["settings-upgrade-to-pro"]
                robot.scrollUntilHittable(upgrade, "Settings' Upgrade to Pro row")
                robot.tap(upgrade, "Settings' Upgrade to Pro row")
                robot.waitUntil("the Settings-context paywall", timeout: 30) {
                    self.app.staticTexts["ChapterFlow Pro"].exists && self.app.buttons["Dismiss"].exists
                }
                certify("Paywall")
                robot.tap(app.buttons["Dismiss"], "the paywall's Dismiss")
                robot.waitUntil("the paywall to close", timeout: 20) {
                    !self.app.staticTexts["ChapterFlow Pro"].exists
                }

                let steps = ProfileSocialSteps(app: app, robot: robot)
                steps.openLoadedProfile()
                certify("Profile")

                certifyPairingConsent(steps)
            }
        }
        certifyAcrossTypeSizes()
    }

    /// Profile → Reading Partners → Invite a reading partner: the consent sheet,
    /// whose Code of Conduct step comes before any invite code exists.
    private func certifyPairingConsent(_ steps: ProfileSocialSteps) {
        let partners = steps.labelled("Reading Partners")
        steps.reveal(partners, "the Reading Partners row")
        robot.tap(partners, "the Reading Partners row")
        robot.waitUntil("the partners list", timeout: 30) {
            self.app.navigationBars["Reading Partners"].exists
        }
        robot.tap(steps.labelled("Invite a reading partner"), "the invite button")
        robot.waitUntil("the pairing consent sheet", timeout: 30) {
            self.app.navigationBars["Reading Partner Request"].exists
        }
        certify("Social — pairing consent and Code of Conduct")
    }
}

/// W7-A11Y-REACH (CL-060, V5-30) — the signed-out surfaces: Welcome and Log In,
/// reached as `SignInFlowTests` reaches them (a launch with no auth bypass).
///
/// The provider-button line (W6-TERMS-ONBOARDING, V5-23) is recorded, not
/// certified: the hermetic configuration has no hosted UI, so Welcome and Log
/// In are email-only by design (`SignInFlowTests.testWelcomeOffersNoFederatedProviderUnderHermeticConfig`)
/// and there is no provider line to capture.
final class AccessibilitySignedOutMatrixTests: AccessibilityMatrixTestCase {

    override var needsAuth: Bool { false }

    func testWelcomeAndLogInAreCertified() {
        for size in AXTypeSize.allCases {
            pass(size) {
                let createAccount = app.buttons["Create an account"]
                robot.waitUntil("Welcome", timeout: 30) { createAccount.exists }
                let dismissReminder = app.buttons["Dismiss the email verification reminder"]
                if dismissReminder.exists {
                    robot.reveal(dismissReminder, "the verification reminder's Dismiss control")
                    robot.tap(dismissReminder, "the verification reminder's Dismiss control")
                    robot.waitUntil("the verification reminder to close") { !dismissReminder.exists }
                }
                certify("Auth — Welcome")

                let logIn = app.buttons["Already have an account? Log in"]
                robot.reveal(logIn, "Welcome's Log in link")
                robot.tap(logIn, "Welcome's Log in link")
                robot.waitUntil("the Log In form", timeout: 20) {
                    self.app.secureTextFields.firstMatch.exists
                        && self.app.buttons["Forgot password?"].exists
                }
                certify("Auth — Log In")
            }
        }
        recordNotCertified(
            "Auth — provider-button line",
            reason: "the hermetic configuration has no hosted UI, so Welcome and Log In draw no "
                + "provider button by design (SignInFlowTests.testWelcomeOffersNoFederatedProviderUnderHermeticConfig); "
                + "it needs a build with the Cognito hosted-UI values (wave-8 owner checklist). W9 checklist"
        )
        certifyAcrossTypeSizes()
    }
}

/// W7-A11Y-REACH (CL-060) — Onboarding's first screen and the wave-6 first-run
/// surfaces, reached as `FirstRunJourneyTests` reaches them (`TestEnv.firstRun`):
/// the first value-prop screen, the Terms and Code of Conduct agreement, and the
/// first answering step with its Back control.
final class AccessibilityFirstRunMatrixTests: AccessibilityMatrixTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        [TestEnv.firstRun: "1"]
    }

    func testOnboardingFirstScreenAndAgreementAreCertified() {
        for size in AXTypeSize.allCases {
            pass(size) {
                let first = app.descendants(matching: .any)["onboarding-valueprop-1"]
                robot.waitUntil("the first value-prop screen", timeout: 45) { first.exists }
                certify("Onboarding — first screen")

                let next = app.buttons["onboarding-valueprop-continue"]
                for index in 1...3 {
                    let screen = app.descendants(matching: .any)["onboarding-valueprop-\(index)"]
                    robot.waitUntil("value-prop screen \(index)") { screen.exists }
                    robot.reveal(next, "the value-prop continue")
                    robot.tap(next, "value-prop \(index) continue")
                }
                let agree = app.buttons["onboarding-terms-agree"]
                robot.waitUntil("the Terms and Code of Conduct agreement", timeout: 30) {
                    agree.exists && agree.isEnabled
                }
                waitForStableFrame(agree, on: "the Terms and Code of Conduct agreement")
                certify("Onboarding — Terms and Code of Conduct agreement")

                robot.reveal(agree, "I Agree")
                robot.tap(agree, "I Agree")
                let back = app.buttons["onboarding-back"]
                robot.waitUntil("the interests step with its Back control", timeout: 30) {
                    self.app.buttons["Psychology"].exists && back.exists
                }
                waitForStableFrame(back, on: "the interests step")
                certify("Onboarding — interests step with Back")
            }
        }
        recordNotCertified(
            "Engagement — scenario consent and Code of Conduct steps",
            reason: "reached only from a chapter's end (Reflect → Apply this chapter → submit a scenario); this "
                + "matrix reaches the chapter end only by paging, which does not reach it at AX5 (AX-02-F4), so "
                + "the steps cannot be captured at both type sizes here. W9 checklist"
        )
        certifyAcrossTypeSizes()
    }

    // Existence can become true while the incoming step is still sliding on screen.
    private func waitForStableFrame(_ element: XCUIElement, on surface: String) {
        var previous = CGRect.null
        var lastChange = ContinuousClock.now
        robot.waitUntil("\(surface) to settle") {
            guard element.exists else { return false }
            let frame = element.frame
            if frame != previous {
                previous = frame
                lastChange = .now
            }
            return !frame.isEmpty && lastChange.duration(to: .now) >= .milliseconds(500)
        }
    }
}
