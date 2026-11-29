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

    /// N = 10. The taps, in order:
    ///
    /// 1. value-prop 1 → Continue
    /// 2. value-prop 2 → Continue
    /// 3. value-prop 3 → Get Started
    /// 4. Terms and Code of Conduct → I Agree (NL-app-store-submission-09: the
    ///    one tap W6-TERMS-ONBOARDING adds; the hermetic stub requires both)
    /// 5. Interests → one topic chip
    /// 6. Interests → Continue
    /// 7. Reading preferences → Continue
    /// 8. Daily goal → Continue
    /// 9. Streak reminders pre-prompt → Not Now
    /// 10. First shelf → Start Reading
    static let declaredTapBudget = 10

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

        // ── 4. The Terms and Code of Conduct agreement ───────────────────────
        // The stub's GET requires both documents, so Get Started stops here:
        // no answering step is reachable before the acceptance is recorded.
        XCTAssertTrue(
            robot.waitUntil("the terms agreement", timeout: 30) { self.agreeButton.isEnabled },
            "Get Started must stop at the Terms and Code of Conduct agreement"
        )
        XCTAssertFalse(app.buttons["Psychology"].exists, "no answering step before the agreement")
        XCTAssertTrue(app.links["Terms of Service"].exists, "the agreement must link the Terms of Service")
        XCTAssertTrue(app.links["Code of Conduct"].exists, "the agreement must link the Code of Conduct")
        tapCounted(agreeButton, "I Agree")

        // ── 5–6. Interests ───────────────────────────────────────────────────
        robot.waitUntil("the interests step") { self.app.buttons["Psychology"].exists }
        tapCounted(app.buttons["Psychology"], "a topic chip")
        tapCounted(app.buttons["onboarding-interests-continue"], "interests continue")

        // ── 7. Reading preferences ───────────────────────────────────────────
        tapCounted(app.buttons["onboarding-reading-prefs-continue"], "reading-prefs continue")

        // ── 8. Daily goal (streak setup) ─────────────────────────────────────
        tapCounted(app.buttons["onboarding-daily-goal-continue"], "daily-goal continue")

        // ── 9. The notification pre-prompt, declined ─────────────────────────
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

        // ── 10. The personalised first shelf, then the app ───────────────────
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

        // ── After the shelf: the one analytics prompt (OD-15) ────────────────
        // Onboarding completed in THIS session and the account has no analytics
        // decision (fresh install; the hermetic settings stub carries no
        // `privacy.analyticsParticipation`), so the prompt appears once, after
        // the shelf. It is outside the onboarding-to-shelf budget above, which is
        // asserted first and unchanged. "Not Now" records the answer and sends
        // nothing.
        let consentPrompt = app.descendants(matching: .any)["analytics-consent-prompt"]
        XCTAssertTrue(
            robot.waitUntil("the analytics consent prompt after onboarding", timeout: 30) {
                consentPrompt.exists
            },
            "the one post-onboarding analytics prompt must appear after the shelf "
                + "(on a reused install an earlier run's answer suppresses it: uninstall first)"
        )
        robot.tap(app.buttons["analytics-consent-not-now"], "the analytics prompt's Not Now")
        XCTAssertTrue(
            robot.waitUntil("the analytics consent prompt to close", timeout: 15) {
                !consentPrompt.exists
            },
            "Not Now must close the prompt"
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
        robot.waitUntil("the terms agreement", timeout: 30) { self.agreeButton.isEnabled }
        robot.tap(agreeButton, "I Agree")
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
        XCTAssertFalse(
            agreeButton.exists,
            "a recorded acceptance is durable: the resumed run is not asked again"
        )
    }

    /// A mis-tapped answer is corrected with Back (CR2-08): Back returns one
    /// step, keeps the answer that was given, "Step N of 4" follows it, and the
    /// corrected answer is the one the shelf shows. Outside the tap budget: the
    /// budget journey above is the shortest path and is unchanged.
    func testBackCorrectsAMisTappedAnswer() {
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
        robot.waitUntil("the terms agreement", timeout: 30) { self.agreeButton.isEnabled }
        XCTAssertFalse(backButton.exists, "the agreement has no Back")
        robot.tap(agreeButton, "I Agree")

        // The mis-tap: Psychology instead of Business.
        robot.waitUntil("the interests step") { self.app.buttons["Psychology"].exists }
        robot.tap(app.buttons["Psychology"], "the mis-tapped topic")
        robot.tap(app.buttons["onboarding-interests-continue"], "interests continue")
        robot.waitUntil("the reading-preferences step") {
            self.app.buttons["onboarding-reading-prefs-continue"].exists
        }
        XCTAssertTrue(stepIndicator("Step 2 of 4").exists, "reading preferences is step 2 of 4")

        // Back: one step, the answer kept, the indicator follows.
        XCTAssertTrue(backButton.isHittable, "an answering step must offer Back")
        XCTAssertGreaterThanOrEqual(backButton.frame.height, 44, "Back must be at least 44 pt tall")
        robot.tap(backButton, "Back")
        XCTAssertTrue(
            robot.waitUntil("the interests step again", timeout: 15) {
                self.app.buttons["onboarding-interests-continue"].exists
            },
            "Back must return to the interests step"
        )
        XCTAssertTrue(app.buttons["Psychology"].isSelected, "Back must keep the answer that was given")
        XCTAssertTrue(stepIndicator("Step 1 of 4").exists, "Step N of 4 must follow Back")

        // The correction.
        robot.tap(app.buttons["Psychology"], "deselect the mis-tapped topic")
        robot.tap(app.buttons["Business"], "the intended topic")
        robot.tap(app.buttons["onboarding-interests-continue"], "interests continue")
        robot.waitUntil("the reading-preferences step") {
            self.app.buttons["onboarding-reading-prefs-continue"].exists
        }
        robot.tap(app.buttons["onboarding-reading-prefs-continue"], "reading-prefs continue")
        robot.waitUntil("the daily-goal step") { self.app.buttons["onboarding-daily-goal-continue"].exists }
        robot.tap(app.buttons["onboarding-daily-goal-continue"], "daily-goal continue")
        robot.waitUntil("the streak reminders pre-prompt") {
            self.app.descendants(matching: .any)["onboarding-streak-preprompt"].exists
        }
        robot.tap(app.buttons["onboarding-preprompt-decline"], "the pre-prompt decline")
        robot.waitUntil("the personalised first shelf") {
            self.app.descendants(matching: .any)["onboarding-first-shelf"].exists
        }
        XCTAssertFalse(backButton.exists, "the shelf has no Back")
        XCTAssertTrue(
            app.descendants(matching: .any)["onboarding-first-shelf-topic-Business"].exists,
            "the shelf must show the corrected answer"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["onboarding-first-shelf-topic-Psychology"].exists,
            "the mis-tapped answer must be gone from the shelf"
        )
    }

    // MARK: - Helpers

    /// Back on the answering steps.
    private var backButton: XCUIElement { app.buttons["onboarding-back"] }

    /// The step indicator, by the label it reads out.
    private func stepIndicator(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// The first-run agreement's one affirmative control.
    private var agreeButton: XCUIElement { app.buttons["onboarding-terms-agree"] }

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

// MARK: - The same first run, at an accessibility type size

/// WP-ONB-03 acceptance 1's `default + AX3` half, on a device.
///
/// ### Why this lane had to be written
///
/// The package-level pins in `FirstRunExperienceTests` render the value props
/// and the shelf at `.accessibility3`, but they run on the macOS package host,
/// where `dynamicTypeSize` does not resize a `Font.TextStyle`: the AX render
/// there is byte-identical to the default one, and those tests say so. The two
/// device lanes that were named as covering the gap do not:
///
/// - `AccessibilityMatrixTestCase` pins the type size by launch argument, but it
///   never sets `TestEnv.firstRun`, so the hermetic launch marks onboarding
///   complete and none of its four surface groups is a first-run surface;
/// - ``FirstRunJourneyTests`` walks the whole first run, but at whatever size the
///   simulator happens to be at — in practice the shipping default.
///
/// So no lane rendered the value props, the pre-prompt or the first shelf at an
/// accessibility size. These are `Spacer`-based `VStack`s with no `ScrollView`,
/// which is exactly the shape that clips when the type ramp grows, and a clipped
/// primary CTA is a first run a user cannot finish.
///
/// ### Why it launches twice
///
/// A launch argument that was *asked for* is not a size that *took effect*, and
/// a lane that cannot tell the difference certifies nothing. So the first launch
/// is pinned at the shipping default and the primary CTA is measured; the second
/// is pinned at AX5 and measured again; and the AX pass is only allowed to make
/// claims after the measurement proves the ramp actually moved. The relaunch
/// resumes rather than restarts — nothing has been answered yet, so the flow
/// comes back at the first value-prop screen.
final class FirstRunJourneyAccessibilityTests: JourneyTestCase {

    /// `UICTContentSizeCategoryAccessibilityXXXL` — AX5, the largest size iOS
    /// offers, and the same size the WP-AX-02 matrix certifies through. The
    /// acceptance criterion names AX3; certifying at AX5 covers it.
    private static let accessibilityCategory = "UICTContentSizeCategoryAccessibilityXXXL"

    /// `UICTContentSizeCategoryL` — the shipping default, pinned rather than
    /// inherited so the "before" half of the measurement is a known size.
    private static let defaultCategory = "UICTContentSizeCategoryL"

    override var journeyLaunchEnvironment: [String: String] {
        [TestEnv.firstRun: "1"]
    }

    override var extraLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", Self.defaultCategory]
    }

    /// This lane launches the app twice and walks the whole first run in the
    /// second launch, so the inherited 300 s allowance is not enough. Still a
    /// bound that fails rather than hangs, and it only takes effect under the
    /// lane's `-test-timeouts-enabled YES` — same as ``JourneyTestCase``'s.
    override func setUp() async throws {
        try await super.setUp()
        executionTimeAllowance = 600
    }

    // MARK: - The lane

    func testFirstRunStaysUsableAtAccessibilityTypeSize() {
        let robot = self.robot

        // ── The default-size measurement ─────────────────────────────────────
        XCTAssertTrue(
            robot.waitUntil("the first-run value-prop sequence to appear", timeout: 45) {
                self.app.buttons["onboarding-valueprop-continue"].exists
            },
            "the first screen after auth must be the value-prop sequence"
        )
        let defaultCTAHeight = app.buttons["onboarding-valueprop-continue"].frame.height
        XCTAssertGreaterThan(defaultCTAHeight, 0, "the default-size CTA must have been measured")

        // ── The AX5 relaunch, and the proof it took ──────────────────────────
        relaunch(pinnedAt: Self.accessibilityCategory)
        XCTAssertTrue(
            robot.waitUntil("the value-prop sequence at AX5", timeout: 45) {
                self.app.buttons["onboarding-valueprop-continue"].exists
            },
            "the first run must come back at the value-prop sequence after the relaunch"
        )
        let accessibilityCTAHeight = app.buttons["onboarding-valueprop-continue"].frame.height
        XCTAssertGreaterThan(
            accessibilityCTAHeight,
            defaultCTAHeight,
            """
            the accessibility type size did not take effect: the primary CTA is \
            \(accessibilityCTAHeight) pt at \(Self.accessibilityCategory) and \
            \(defaultCTAHeight) pt at \(Self.defaultCategory). Everything below \
            this line would then be a default-size run wearing an AX label.
            """
        )

        // ── 1–3. The value props ─────────────────────────────────────────────
        for index in 1...3 {
            robot.waitUntil("value-prop screen \(index) at AX5") {
                self.app.descendants(matching: .any)["onboarding-valueprop-\(index)"].exists
            }
            requireUsable(app.buttons["onboarding-valueprop-continue"], "value-prop \(index) CTA")
            requireUsable(app.buttons["onboarding-valueprop-skip"], "value-prop \(index) skip")
            robot.tap(app.buttons["onboarding-valueprop-continue"], "value-prop \(index) continue")
        }

        // ── The Terms and Code of Conduct agreement ──────────────────────────
        let agree = app.buttons["onboarding-terms-agree"]
        XCTAssertTrue(
            robot.waitUntil("the terms agreement at AX5", timeout: 30) { agree.isEnabled },
            "Get Started must stop at the agreement at AX5 too"
        )
        requireUsable(agree, "the I Agree control")
        robot.tap(agree, "I Agree")

        // ── 4–5. Interests ───────────────────────────────────────────────────
        robot.waitUntil("the interests step at AX5") { self.app.buttons["Psychology"].exists }
        requireUsable(app.buttons["Psychology"], "a topic chip")
        robot.tap(app.buttons["Psychology"], "a topic chip")
        requireUsable(app.buttons["onboarding-interests-continue"], "the interests CTA")
        robot.tap(app.buttons["onboarding-interests-continue"], "interests continue")

        // ── 6. Reading preferences ───────────────────────────────────────────
        robot.waitUntil("the reading-preferences step at AX5") {
            self.app.buttons["onboarding-reading-prefs-continue"].exists
        }
        requireUsable(app.buttons["onboarding-reading-prefs-continue"], "the reading-prefs CTA")
        robot.tap(app.buttons["onboarding-reading-prefs-continue"], "reading-prefs continue")

        // ── 7. Daily goal ────────────────────────────────────────────────────
        robot.waitUntil("the daily-goal step at AX5") {
            self.app.buttons["onboarding-daily-goal-continue"].exists
        }
        requireUsable(app.buttons["onboarding-daily-goal-continue"], "the daily-goal CTA")
        robot.tap(app.buttons["onboarding-daily-goal-continue"], "daily-goal continue")

        // ── 8. The pre-prompt: both answers have to be reachable ─────────────
        // A pre-prompt whose decline has been pushed off screen at an
        // accessibility size is not a choice, and the one-shot system dialog is
        // what sits behind the other button.
        robot.waitUntil("the streak reminders pre-prompt at AX5") {
            self.app.descendants(matching: .any)["onboarding-streak-preprompt"].exists
        }
        requireUsable(app.buttons["onboarding-preprompt-accept"], "the pre-prompt accept")
        requireUsable(app.buttons["onboarding-preprompt-decline"], "the pre-prompt decline")
        robot.tap(app.buttons["onboarding-preprompt-decline"], "the pre-prompt decline")

        // ── 9. The first shelf ───────────────────────────────────────────────
        robot.waitUntil("the personalised first shelf at AX5") {
            self.app.descendants(matching: .any)["onboarding-first-shelf"].exists
        }
        XCTAssertTrue(
            robot.waitUntil("the chosen topic on the shelf at AX5", timeout: 10) {
                self.app.descendants(matching: .any)["onboarding-first-shelf-topic-Psychology"].exists
            },
            "the first shelf must still name the topic this run chose at AX5"
        )
        requireUsable(app.buttons["onboarding-first-shelf-start"], "the first-shelf CTA")
        robot.tap(app.buttons["onboarding-first-shelf-start"], "start reading")
        robot.waitForShell()
    }

    // MARK: - Helpers

    /// Terminates and relaunches with the content-size category pinned.
    ///
    /// `UIPreferredContentSizeCategoryName` is read at launch, so the size can
    /// only be changed by launching again. The account reset is dropped for the
    /// same reason ``JourneyTestCase/relaunchApp()`` drops it: this relaunch is
    /// meant to resume the run in progress, not hand the app a blank disk.
    private func relaunch(pinnedAt category: String) {
        app.launchEnvironment.removeValue(forKey: TestEnv.resetAccountState)
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", category]
        app.terminate()
        robot.waitUntil("the app to terminate", timeout: 30) {
            self.app.state == .notRunning
        }
        app.launch()
        robot.waitUntil("the app to be running again", timeout: 60) {
            self.app.state == .runningForeground
        }
        // The journey budget is per-launch here: the second pass is a second
        // walk, not a continuation of the first, and charging it for the first
        // launch would fail this lane on the budget rather than on the app.
        budget.start()
    }

    /// A control the user must be able to reach: it exists, it is hittable, and
    /// its frame is inside the window.
    ///
    /// The frame check is the one that catches the AX failure mode. `isHittable`
    /// is true for a control whose centre is on screen even when its edges have
    /// been pushed past the bottom of the display, which is precisely what a
    /// `Spacer`-based column does as the type ramp grows.
    private func requireUsable(
        _ element: XCUIElement,
        _ name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(element.exists, "\(name) must exist at AX5", file: file, line: line)
        guard element.exists else { return }
        XCTAssertTrue(element.isHittable, "\(name) must be reachable at AX5", file: file, line: line)
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(
            window.contains(element.frame),
            "\(name) is off screen at AX5: \(element.frame) is not inside \(window)",
            file: file,
            line: line
        )
    }
}
