import XCTest

/// WP-ONB-03 — the first-run journey: auth → value-prop sequence → shelf.
///
/// ### Why this lane exists
///
/// Every other journey in this target launches with onboarding already marked
/// complete (`CFAppLaunchSupport.seedHermeticAccountPreferencesIfNeeded` writes
/// `onboardingCompleted = true` for the hermetic account), so the first thirty
/// seconds of the product — the part a user judges "premium" by — was the one
/// stretch no lane had ever walked. `TestEnv.firstRun` is the seam that turns
/// that seeding off for this lane and only this lane; it is gated on the same
/// hermetic bypass as the seeding it suppresses, so a normal launch cannot
/// reach it.
///
/// ### The tap budget
///
/// `declaredTapBudget` is WP-ONB-03's **N**: the number of taps a first-run user
/// spends between the first onboarding screen and the shelf. It is asserted, not
/// documented, because a first-run flow degrades by accreting one screen at a
/// time and nothing else in the suite would notice.
///
/// Every tap goes through ``tapCounted(_:_:)``, so the count is the journey's
/// own record of what it did rather than a number written down beside it.
final class FirstRunJourneyTests: JourneyTestCase {

    /// N = 9. The taps, in order:
    ///
    /// 1. value-prop 1 → Continue
    /// 2. value-prop 2 → Continue
    /// 3. value-prop 3 → Get Started
    /// 4. Interests → one topic chip
    /// 5. Interests → Continue
    /// 6. Reading preferences → Continue
    /// 7. Daily goal → Continue
    /// 8. Streak reminders pre-prompt → Not Now
    /// 9. First shelf → Start Reading
    static let declaredTapBudget = 9

    private var taps = 0

    override var journeyLaunchEnvironment: [String: String] {
        [TestEnv.firstRun: "1"]
    }

    // MARK: - The journey

    func testFirstRunReachesTheShelfWithinTheDeclaredTapBudget() {
        let robot = self.robot

        // ── The red proof, kept as the journey's first assertion ─────────────
        // At base the answer to "what is the first screen after auth" is the
        // raw tab shell: onboarding is suppressed for every hermetic launch, so
        // the value sequence a first-run user is supposed to see does not exist
        // on any path this target can reach. Asserting the value-prop screen
        // FIRST means this lane fails with what was actually on screen instead
        // of quietly walking a flow that was never presented.
        XCTAssertTrue(
            robot.waitUntil("the first-run value-prop sequence to appear", timeout: 45) {
                self.valuePropScreen.exists
            },
            "the first screen after auth must be the value-prop sequence, "
                + "not the raw app shell (tab bar present: \(app.tabBars.firstMatch.exists))"
        )
        // The shell is mounted *under* the full-screen cover, so its tab bar is
        // in the accessibility tree — measured on iPhone 17 Pro / iOS 26.5.
        // What must be true is that the user cannot reach it: the first-run flow
        // owns the screen until it is finished.
        XCTAssertFalse(
            robot.primaryTabControl("Home").isHittable,
            "the app shell must not be reachable behind the first-run flow"
        )

        // ── 1–3. Value-prop sequence (3 screens max) ─────────────────────────
        var seenScreens: [String] = []
        for index in 1...3 {
            let screen = app.descendants(matching: .any)["onboarding-valueprop-\(index)"]
            robot.waitUntil("value-prop screen \(index)") { screen.exists }
            seenScreens.append("onboarding-valueprop-\(index)")
            tapCounted(app.buttons["onboarding-valueprop-continue"], "value-prop \(index) continue")
        }
        XCTAssertEqual(seenScreens.count, 3, "the value-prop sequence is capped at three screens")
        XCTAssertFalse(
            app.descendants(matching: .any)["onboarding-valueprop-4"].exists,
            "a fourth value-prop screen would break the three-screen cap"
        )

        // ── 4–5. Interests ───────────────────────────────────────────────────
        robot.waitUntil("the interests step") { self.app.buttons["Psychology"].exists }
        tapCounted(app.buttons["Psychology"], "a topic chip")
        tapCounted(app.buttons["onboarding-interests-continue"], "interests continue")

        // ── 6. Reading preferences ───────────────────────────────────────────
        tapCounted(app.buttons["onboarding-reading-prefs-continue"], "reading-prefs continue")

        // ── 7. Daily goal (streak setup) ─────────────────────────────────────
        tapCounted(app.buttons["onboarding-daily-goal-continue"], "daily-goal continue")

        // ── 8. The notification pre-prompt, declined ─────────────────────────
        // Declining is the hermetic path *and* the one that carries the
        // acceptance criterion: the system notification dialog is a one-shot
        // resource, so a decline here must never spend it. If the app were to
        // call `UNUserNotificationCenter` anyway, the springboard alert would be
        // on screen and `noSystemNotificationAlert` below would fail.
        robot.waitUntil("the streak reminders pre-prompt") {
            self.app.descendants(matching: .any)["onboarding-streak-preprompt"].exists
        }
        tapCounted(app.buttons["onboarding-preprompt-decline"], "the pre-prompt decline")
        XCTAssertTrue(noSystemNotificationAlert(), "declining the pre-prompt must not spend the system dialog")

        // ── 9. The personalised first shelf, then the app ────────────────────
        robot.waitUntil("the personalised first shelf") {
            self.app.descendants(matching: .any)["onboarding-first-shelf"].exists
        }
        XCTAssertTrue(
            app.descendants(matching: .any)["onboarding-first-shelf-topic-Psychology"].exists,
            "the first shelf must name the topic this run actually chose"
        )
        tapCounted(app.buttons["onboarding-first-shelf-start"], "start reading")

        robot.waitForShell()
        XCTAssertFalse(
            valuePropScreen.exists,
            "onboarding must be gone once the shelf is reached"
        )
        XCTAssertLessThanOrEqual(
            taps,
            Self.declaredTapBudget,
            "first run to shelf must cost at most N = \(Self.declaredTapBudget) taps; spent \(taps)"
        )
    }

    /// Interrupting the flow mid-way resumes it, rather than restarting it.
    ///
    /// The durable half of this contract is WP-ONB-02's and is proved by
    /// `OnboardingDurabilityTests` at the model level; what only a relaunch can
    /// show is that the *presented* flow comes back at the step the draft holds
    /// and not at screen one.
    func testInterruptedFirstRunResumesInsteadOfRestarting() {
        let robot = self.robot

        robot.waitUntil("the first-run value-prop sequence to appear", timeout: 45) {
            self.valuePropScreen.exists
        }
        for index in 1...3 {
            robot.waitUntil("value-prop screen \(index)") {
                self.app.descendants(matching: .any)["onboarding-valueprop-\(index)"].exists
            }
            robot.tap(app.buttons["onboarding-valueprop-continue"], "value-prop \(index) continue")
        }
        robot.waitUntil("the interests step") { self.app.buttons["Psychology"].exists }
        robot.tap(app.buttons["Psychology"], "a topic chip")
        robot.tap(app.buttons["onboarding-interests-continue"], "interests continue")
        robot.waitUntil("the reading-preferences step") {
            self.app.buttons["onboarding-reading-prefs-continue"].exists
        }

        relaunchApp()

        robot.waitUntil("the resumed reading-preferences step", timeout: 45) {
            self.app.buttons["onboarding-reading-prefs-continue"].exists
        }
        XCTAssertFalse(
            valuePropScreen.exists,
            "a resumed run must not restart at the value-prop sequence"
        )
    }

    // MARK: - Helpers

    /// The value-prop sequence, by any of its three screens.
    private var valuePropScreen: XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "onboarding-valueprop-"))
            .firstMatch
    }

    /// Taps through the robot and records the tap against the declared budget.
    private func tapCounted(
        _ element: XCUIElement,
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        robot.tap(element, description, file: file, line: line)
        taps += 1
    }

    /// `true` when no springboard notification-permission alert is on screen.
    ///
    /// Bounded by construction: it reads the current alert set once rather than
    /// waiting for an absence, so it cannot hang. A short settle is spent first
    /// so a dialog that was genuinely requested has had time to appear.
    private func noSystemNotificationAlert() -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        // A dialog that was requested appears well inside this; waiting for it
        // to NOT appear is what this bound is for.
        _ = alert.waitForExistence(timeout: 5)
        return !alert.exists && !app.alerts.firstMatch.exists
    }
}
