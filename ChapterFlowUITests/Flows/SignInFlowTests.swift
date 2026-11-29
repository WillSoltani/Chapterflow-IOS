import XCTest

/// XCUITests for the sign-in flow.
///
/// Two perspectives are covered:
///
/// 1. **Unauthenticated state** — the app shows the WelcomeView / auth forms.
///    Fields, buttons and validation states are verified.
/// 2. **Pre-authenticated state** (bypass) — the app lands directly on the
///    main tab shell.  Verifies the home tab loads with stub catalog data.
///
/// The stub server (``CF_STUB_SERVER=1``) satisfies all REST API calls with
/// fixture-backed responses; real Cognito is never contacted.
final class SignInFlowTests: CFUITestCase {

    // MARK: - Unauthenticated state

    /// Launch without auth bypass and verify the auth screen appears.
    func testAuthScreenAppearsWhenNotSignedIn() throws {
        app.terminate()

        let freshApp = XCUIApplication()
        freshApp.launchEnvironment[TestEnv.stubServer] = "1"
        freshApp.launchEnvironment[TestEnv.hermeticConfiguration] = "1"
        // Deliberately omit bypassAuth so the app starts unauthenticated.
        freshApp.launch()
        defer { freshApp.terminate() }

        let createAccount = freshApp.buttons["Create an account"]
        let appleButton = freshApp.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'apple'")
        ).firstMatch
        let logInButton = freshApp.buttons["Already have an account? Log in"]

        XCTAssertTrue(createAccount.waitForExistence(timeout: 10))
        XCTAssertTrue(logInButton.waitForExistence(timeout: 3))
        XCTAssertFalse(appleButton.exists, "Unavailable Apple sign-in must not expose a false-success control")
    }

    /// FEDERATED (OD-12, invariant 6): with no hosted UI configured, which is
    /// the hermetic configuration and every build until the keys are wired,
    /// Welcome and Log In are the email-only screens: no Apple or Google
    /// control exists to reach the hosted UI.
    func testWelcomeOffersNoFederatedProviderUnderHermeticConfig() throws {
        app.terminate()

        let freshApp = XCUIApplication()
        freshApp.launchEnvironment[TestEnv.stubServer] = "1"
        freshApp.launchEnvironment[TestEnv.hermeticConfiguration] = "1"
        freshApp.launch()
        defer { freshApp.terminate() }

        let providerControl = NSPredicate(
            format: "identifier BEGINSWITH 'auth.federated.' OR label CONTAINS[c] 'apple' OR label CONTAINS[c] 'google'"
        )
        // The email entry is drawn first, so an absent provider control is a
        // real absence on a rendered screen, not a screen that never appeared.
        let createAccount = freshApp.buttons["Create an account"]
        XCTAssertTrue(createAccount.waitForExistence(timeout: 10))
        XCTAssertFalse(freshApp.buttons.matching(providerControl).firstMatch.exists, "Welcome must be email-only")

        let logIn = freshApp.buttons["Already have an account? Log in"]
        XCTAssertTrue(logIn.waitForExistence(timeout: 3))
        logIn.tap()
        XCTAssertTrue(freshApp.secureTextFields.firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(freshApp.buttons["Forgot password?"].waitForExistence(timeout: 3))
        XCTAssertFalse(freshApp.buttons.matching(providerControl).firstMatch.exists, "Log In must be email-only")
    }

    /// VERIFY (CL-030): a person who signed up and relaunched gets back to the
    /// code screen from Welcome, with Resend on offer, and a dismissed entry
    /// stays gone across a relaunch.
    func testWelcomeVerifyEntryOpensTheCodeScreenAndDismissIsDurable() throws {
        app.terminate()

        let seeded = XCUIApplication()
        seeded.launchEnvironment[TestEnv.stubServer] = "1"
        seeded.launchEnvironment[TestEnv.hermeticConfiguration] = "1"
        seeded.launchEnvironment["CF_UITEST_PENDING_VERIFICATION"] = "reader@example.com"
        seeded.launch()

        let entry = seeded.buttons["Verify your email"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10), "A pending verification must offer the Verify entry")
        entry.tap()

        XCTAssertTrue(seeded.staticTexts["Check Your Email"].waitForExistence(timeout: 5))
        let address = seeded.staticTexts.matching(NSPredicate(format: "label CONTAINS 'reader@example.com'")).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 3), "The code screen must name the pending address")
        let resend = seeded.buttons["Resend code"]
        XCTAssertTrue(resend.waitForExistence(timeout: 3))
        XCTAssertTrue(resend.isEnabled, "Resend must be available on the way back to the code screen")

        seeded.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5), "Back must not lose the pending verification")
        seeded.buttons["Dismiss the email verification reminder"].tap()
        XCTAssertTrue(seeded.buttons["Create an account"].waitForExistence(timeout: 5))
        XCTAssertFalse(entry.exists, "A dismissed verification must leave Welcome")
        seeded.terminate()

        let relaunched = XCUIApplication()
        relaunched.launchEnvironment[TestEnv.stubServer] = "1"
        relaunched.launchEnvironment[TestEnv.hermeticConfiguration] = "1"
        relaunched.launch()
        defer { relaunched.terminate() }
        XCTAssertTrue(relaunched.buttons["Create an account"].waitForExistence(timeout: 10))
        XCTAssertFalse(relaunched.buttons["Verify your email"].exists, "A dismissed verification must stay gone")
    }

    /// NL-app-store-submission-09 (OD-20): sign-up names both documents by
    /// Create Account, each a link the reader can open. Recording the acceptance
    /// is the first-run gate's job, not this screen's.
    func testSignUpShowsTheTermsAndConductAgreement() throws {
        app.terminate()

        let freshApp = XCUIApplication()
        freshApp.launchEnvironment[TestEnv.stubServer] = "1"
        freshApp.launchEnvironment[TestEnv.hermeticConfiguration] = "1"
        freshApp.launch()
        defer { freshApp.terminate() }

        let createAnAccount = freshApp.buttons["Create an account"]
        XCTAssertTrue(createAnAccount.waitForExistence(timeout: 10))
        createAnAccount.tap()

        let createAccount = freshApp.buttons["Create Account"]
        XCTAssertTrue(createAccount.waitForExistence(timeout: 8), "the sign-up form must be on screen")
        let terms = freshApp.links["Terms of Service"]
        let conduct = freshApp.links["Code of Conduct"]
        XCTAssertTrue(terms.waitForExistence(timeout: 5), "sign-up must link the Terms of Service")
        XCTAssertTrue(conduct.exists, "sign-up must link the Code of Conduct")
        XCTAssertTrue(terms.isHittable, "the Terms link must be reachable by Create Account")
        XCTAssertTrue(conduct.isHittable, "the Conduct link must be reachable by Create Account")
        XCTAssertLessThan(terms.frame.minY, createAccount.frame.minY, "the agreement sits by Create Account, above it")
    }

    /// Navigate to the log-in form and verify the field layout.
    func testLogInFormHasExpectedFields() throws {
        app.terminate()

        let freshApp = XCUIApplication()
        freshApp.launchEnvironment[TestEnv.stubServer] = "1"
        freshApp.launchEnvironment[TestEnv.hermeticConfiguration] = "1"
        freshApp.launch()
        defer { freshApp.terminate() }

        // Tap through to the log-in screen.
        let logInButton = freshApp.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'log in' OR label CONTAINS[c] 'sign in'")
        ).firstMatch

        XCTAssertTrue(logInButton.waitForExistence(timeout: 10), "Signed-out hermetic launch must show Log In")
        logInButton.tap()

        // The log-in form must contain an email field and a password field.
        let emailField    = freshApp.textFields.firstMatch
        let passwordField = freshApp.secureTextFields.firstMatch

        XCTAssert(
            emailField.waitForExistence(timeout: 8),
            "Log-in form must have an email text field"
        )
        XCTAssert(
            passwordField.waitForExistence(timeout: 5),
            "Log-in form must have a password secure field"
        )
    }

    /// Verify the sign-in button is disabled until both fields are populated.
    func testSignInButtonDisabledWhenFieldsEmpty() throws {
        app.terminate()

        let freshApp = XCUIApplication()
        freshApp.launchEnvironment[TestEnv.stubServer] = "1"
        freshApp.launchEnvironment[TestEnv.hermeticConfiguration] = "1"
        freshApp.launch()
        defer { freshApp.terminate() }

        let logInButton = freshApp.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'log in' OR label CONTAINS[c] 'sign in'")
        ).firstMatch

        XCTAssertTrue(logInButton.waitForExistence(timeout: 10), "Signed-out hermetic launch must show Log In")
        logInButton.tap()

        let submitButton = freshApp.buttons["Log In"]
        XCTAssertTrue(submitButton.waitForExistence(timeout: 5))
        XCTAssertFalse(submitButton.isEnabled, "Log In must remain disabled while credentials are empty")
    }

    // MARK: - Authenticated state (bypass)

    /// With auth bypass, the main tab shell must appear immediately.
    func testShellAppearsWithAuthBypass() {
        assertShellLoaded()
    }

    /// Tab bar must contain at least 3 tabs.
    func testTabBarHasExpectedTabs() {
        let tabBar = app.tabBars.firstMatch
        XCTAssert(tabBar.waitForExistence(timeout: 20), "Tab bar must appear")
        XCTAssertGreaterThanOrEqual(
            tabBar.buttons.count, 3,
            "Tab bar should have at least 3 tabs (Home, Library, Settings)"
        )
    }

    /// The app title / home content renders without an error state.
    func testHomeLoadsWithStubData() {
        assertShellLoaded()
        AppRobot(app: app).assertNoErrorState()
    }

    // MARK: - Configuration boundary

    /// With no test flags, the supplied Debug configuration remains unchanged.
    /// The CI-style placeholder build must therefore fail closed.
    func testNormalDebugConfigurationRemainsUntouchedWithoutTestFlags() {
        app.terminate()

        let normalDebugApp = XCUIApplication()
        normalDebugApp.launch()
        defer { normalDebugApp.terminate() }

        XCTAssertTrue(
            normalDebugApp.scrollViews["invalid-development-configuration"]
                .waitForExistence(timeout: 10),
            "A no-flag Debug launch must not synthesize a service configuration"
        )
        XCTAssertFalse(normalDebugApp.tabBars.firstMatch.exists)
    }

    /// Auth bypass seeds only the local session. Without both service-test flags,
    /// it must not select the synthetic API/Cognito configuration.
    func testAuthBypassAloneDoesNotActivateHermeticConfiguration() {
        app.terminate()

        let bypassOnlyApp = XCUIApplication()
        bypassOnlyApp.launchEnvironment[TestEnv.bypassAuth] = "1"
        bypassOnlyApp.launch()
        defer { bypassOnlyApp.terminate() }

        XCTAssertTrue(
            bypassOnlyApp.scrollViews["invalid-development-configuration"]
                .waitForExistence(timeout: 10),
            "Auth bypass alone must leave the supplied placeholder configuration invalid"
        )
        XCTAssertFalse(bypassOnlyApp.tabBars.firstMatch.exists)
    }

    /// A normal launch using the committed example placeholders must stop at
    /// the dedicated setup root before any auth or live product UI appears.
    func testPlaceholderConfigurationFailsClosedBeforeAuthUI() {
        app.terminate()

        let normalDebugApp = XCUIApplication()
        normalDebugApp.launchEnvironment[TestEnv.stubServer] = "1"
        normalDebugApp.launchEnvironment[TestEnv.invalidConfiguration] = "1"
        normalDebugApp.launch()
        defer { normalDebugApp.terminate() }

        XCTAssertTrue(
            normalDebugApp.scrollViews["invalid-development-configuration"]
                .waitForExistence(timeout: 10),
            "Placeholder Debug configuration must show the setup root"
        )
        let identifiedElements = normalDebugApp.descendants(matching: .any)
        XCTAssertTrue(identifiedElements["invalid-config-heading"].exists)
        XCTAssertTrue(identifiedElements["invalid-config-guidance"].exists)
        let supportCode = identifiedElements["invalid-config-support-code"]
        XCTAssertTrue(supportCode.exists)
        XCTAssertEqual(supportCode.label, "Support code: CF-DEV-CFG-001")
        XCTAssertFalse(normalDebugApp.tabBars.firstMatch.exists)

        let login = normalDebugApp.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'log in' OR label CONTAINS[c] 'sign in'")
        ).firstMatch
        XCTAssertFalse(login.exists, "Invalid configuration must not reveal login UI")
    }

    /// The base test launch uses both explicit hermetic flags and therefore
    /// continues to reach the deterministic signed-in shell.
    func testExplicitHermeticConfigurationReachesTestShell() {
        assertShellLoaded()
        XCTAssertFalse(app.otherElements["invalid-development-configuration"].exists)
    }

    // MARK: -

    // CFUITestCase.needsAuth defaults to true; setUp() already applies bypass.
}

final class GuestBrowsingFlowTests: CFUITestCase {
    override var needsAuth: Bool { false }

    /// Signed-out guest entry must reach public Home and Library without creating an account scope.
    func testGuestBrowsingReachesPublicHomeAndLibrary() {
        let signedOutTransition = app.activityIndicators["Signing you out"]
        XCTAssertFalse(
            signedOutTransition.waitForExistence(timeout: 2),
            "Settled signed-out launch must not start account teardown"
        )

        let browseButton = app.buttons[
            "Continue browsing without creating an account"
        ]
        XCTAssertTrue(
            browseButton.waitForExistence(timeout: 10),
            "Signed-out launch must expose the guest browsing action"
        )
        browseButton.tap()

        XCTAssertTrue(
            app.tabBars.firstMatch.waitForExistence(timeout: 20),
            "Guest entry must reach the tab shell"
        )
        XCTAssertTrue(
            app.navigationBars["Home"].waitForExistence(timeout: 20),
            "Guest Home must render"
        )

        let libraryTab = app.tabBars.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'librar'")
        ).firstMatch
        XCTAssertTrue(
            libraryTab.waitForExistence(timeout: 5),
            "Guest Library tab must be reachable"
        )
        // The guest account affordance occupies the upper part of the iOS 26
        // tab-bar hit region; select the exposed lower portion of Library.
        libraryTab.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)
        ).tap()

        XCTAssertTrue(
            app.navigationBars["Library"].waitForExistence(timeout: 20),
            "Guest Library must render"
        )
        XCTAssertTrue(
            app.cells.firstMatch.waitForExistence(timeout: 60),
            "Guest Library must show catalog content from the stub server"
        )
    }

    /// CL-171 / OD-18, red-team K: a guest's Settings tab is a reduced Settings
    /// (legal, About, one create-account row), not a sign-up wall, and shows no
    /// account section.
    func testGuestSettingsShowsLegalAndAbout() {
        openGuestSettings()

        XCTAssertFalse(
            app.staticTexts["Create a free account to access settings."].exists,
            "Guest Settings must not be the sign-up wall"
        )
        XCTAssertTrue(
            app.buttons["guest-settings-create-account"].waitForExistence(timeout: 10),
            "Guest Settings must offer one way to create an account"
        )
        for label in [
            "Open Privacy Policy in browser",
            "Open Terms of Service in browser",
            "Open Refund Policy in browser",
            "Open Data Rights page in browser"
        ] {
            XCTAssertTrue(revealGuestSettingsElement(label), "Guest Settings must link \(label)")
        }
        XCTAssertTrue(
            revealGuestSettingsElement("App version", prefixMatch: true),
            "Guest Settings must show the app version in About"
        )
        for accountOnly in [
            "Sign out of ChapterFlow",
            "Export my ChapterFlow data",
            "Delete account permanently",
            "settings-analytics-consent"
        ] {
            XCTAssertFalse(
                app.descendants(matching: .any)[accountOnly].exists,
                "Guest Settings must not show the account-only control \(accountOnly)"
            )
        }
    }

    /// OD-18, red-team Z: a guest sets the app appearance from Settings with no
    /// account; the device-level choice is restored to System before the test
    /// ends so it cannot leak into a later journey on the same install.
    func testGuestSettingsShowsLegalAboutAndAppearance() {
        openGuestSettings()

        let picker = app.segmentedControls["settings.appearance"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "Guest Settings must show the Appearance control")
        let dark = picker.buttons["Dark"]
        let system = picker.buttons["System"]
        XCTAssertTrue(dark.waitForExistence(timeout: 5))
        XCTAssertTrue(system.waitForSelection(timeout: 5), "A fresh device follows the system appearance")

        dark.tap()
        XCTAssertTrue(
            dark.waitForSelection(timeout: 5),
            "Choosing Dark must take effect for a guest with no account"
        )
        XCTAssertTrue(
            app.navigationBars["Settings"].exists,
            "Changing the appearance must not leave Settings or rebuild the shell"
        )

        system.tap()
        XCTAssertTrue(system.waitForSelection(timeout: 5), "The device appearance must be restored to System")

        XCTAssertTrue(
            revealGuestSettingsElement("Open Privacy Policy in browser"),
            "Guest Settings must keep its legal rows"
        )
        XCTAssertTrue(
            revealGuestSettingsElement("App version", prefixMatch: true),
            "Guest Settings must keep About"
        )
    }

    // MARK: - Guest Settings helpers

    private func openGuestSettings() {
        let browseButton = app.buttons["Continue browsing without creating an account"]
        XCTAssertTrue(
            browseButton.waitForExistence(timeout: 10),
            "Signed-out launch must expose the guest browsing action"
        )
        browseButton.tap()
        XCTAssertTrue(
            app.tabBars.firstMatch.waitForExistence(timeout: 20),
            "Guest entry must reach the tab shell"
        )
        let settingsTab = app.tabBars.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'settings'")
        ).firstMatch
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 5), "Guest Settings tab must be reachable")
        // The guest account affordance occupies the upper part of the iOS 26
        // tab-bar hit region; select the exposed lower portion of the tab.
        settingsTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        XCTAssertTrue(
            app.navigationBars["Settings"].waitForExistence(timeout: 20),
            "Guest Settings must render"
        )
    }

    /// Scrolls the Settings form until an element labelled `label` exists.
    private func revealGuestSettingsElement(_ label: String, prefixMatch: Bool = false) -> Bool {
        let predicate = prefixMatch
            ? NSPredicate(format: "label BEGINSWITH %@", label)
            : NSPredicate(format: "label == %@", label)
        let element = app.descendants(matching: .any).matching(predicate).firstMatch
        for _ in 0..<6 {
            if element.waitForExistence(timeout: 2) { return true }
            app.swipeUp()
        }
        return element.exists
    }
}

private extension XCUIElement {
    /// Waits for a segment to report itself selected (gated on the element, not
    /// on an instantaneous sample).
    func waitForSelection(timeout: TimeInterval) -> Bool {
        let selected = NSPredicate(format: "isSelected == true")
        let expectation = XCTNSPredicateExpectation(predicate: selected, object: self)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}

/// WP-NAV-01A proves real URL delivery through one continuous, hermetic app
/// process. The extra flag enables a DEBUG-only in-memory auth transition; the
/// base class already supplies the stub server and hermetic configuration.
final class ExactNavigationFlowTests: CFUITestCase {
    override var needsAuth: Bool { false }
    override var extraLaunchEnvironment: [String: String] {
        ["CF_UITEST_DEFERRED_AUTH": "1"]
    }

    func testSignedOutChapterLinkReplaysExactReaderAfterHermeticSignIn() {
        assertExists(
            app.buttons["Create an account"],
            message: "The route must begin from a settled signed-out launch"
        )

        app.open(URL(string: "chapterflow://book/b-atomic-habits/chapter/1")!)

        let completeSignIn = app.buttons["hermetic-auth-complete"]
        assertExists(
            completeSignIn,
            message: "A private chapter link must preserve its request behind the auth gate"
        )
        XCTAssertFalse(app.buttons["Close reader"].exists)
        completeSignIn.tap()

        assertExists(
            app.buttons["Close reader"],
            message: "The exact pending chapter must open only after scope activation",
            timeout: 60
        )
        assertExists(
            app.staticTexts["The Surprising Power of Atomic Habits"],
            message: "Chapter 1 from the requested book must be visible",
            timeout: 60
        )
    }

    func testGuestBookLinkOpensExactPublicDetailWithoutPrivateReader() {
        let browse = app.buttons["Continue browsing without creating an account"]
        assertExists(browse)
        browse.tap()
        assertExists(app.tabBars.firstMatch, timeout: 20)

        app.open(URL(string: "chapterflow://book/b-atomic-habits")!)

        assertExists(
            app.navigationBars["Atomic Habits"],
            message: "The exact public Book Detail must replace the guest Library stack",
            timeout: 60
        )
        assertExists(
            app.buttons["Sign in to Read"],
            message: "Guest detail must retain the public sign-in boundary",
            timeout: 30
        )
        XCTAssertFalse(
            app.buttons["Close reader"].exists,
            "A public guest route must not create a private reader shell"
        )
    }
}
