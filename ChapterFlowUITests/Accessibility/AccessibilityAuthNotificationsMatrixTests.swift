import XCTest

/// W7-A11Y-REACH (V5-30) — the email-verification code screen, reached as
/// `SignInFlowTests.testWelcomeVerifyEntryOpensTheCodeScreenAndDismissIsDurable`
/// reaches it: a signed-out launch with a pending verification seeded, then
/// Welcome's "Verify your email" entry.
///
/// Reauth and the degraded-local-auth screen are recorded, not certified: no
/// hermetic launch seam puts the session into either state (the launch seams are
/// `ChapterFlow/TestSupport`, read-only here), so neither can be brought on
/// screen through the product's controls on this lane.
final class AccessibilityVerifyMatrixTests: AccessibilityMatrixTestCase {

    override var needsAuth: Bool { false }

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_UITEST_PENDING_VERIFICATION": "reader@example.com"]
    }

    func testVerifyEmailIsCertified() {
        for size in AXTypeSize.allCases {
            pass(size) {
                let entry = app.buttons["Verify your email"]
                robot.waitUntil("Welcome's Verify your email entry", timeout: 30) { entry.exists }
                certify("Auth — Welcome with pending verification")
                robot.reveal(entry, "Welcome's Verify your email entry")
                robot.tap(entry, "Welcome's Verify your email entry")
                robot.waitUntil("the code screen", timeout: 20) {
                    self.app.staticTexts["Check Your Email"].exists && self.app.buttons["Resend code"].exists
                }
                certify("Auth — Verify email")
            }
        }
        recordNotCertified(
            "Auth — Reauth",
            reason: "no hermetic launch seam puts the session into .reauthRequired (ReauthView); the seams live "
                + "in ChapterFlow/TestSupport, read-only for this package. W9 checklist"
        )
        recordNotCertified(
            "Auth — local auth degraded",
            reason: "no hermetic launch seam produces LocalAuthDegradedView (CF_SESSION_DAMAGED_ACCOUNT_STORE "
                + "drives the account-store recovery, not this screen); the seams live in ChapterFlow/TestSupport, "
                + "read-only for this package. W9 checklist"
        )
        certifyAcrossTypeSizes()
    }
}

/// W7-A11Y-REACH (V5-30) — the notification controls, reached as
/// `NotificationsJourneyTests` reaches them: the not-yet-synced notice with
/// Retry (the stub fails the first settings write) and the inbox with Load More
/// (the stub serves two pages). Discovery found blockers for Announcement pushes.
final class AccessibilityNotificationsMatrixTests: AccessibilityMatrixTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_NOTIFICATIONS_PAGED": "1", "CF_STUB_SETTINGS_WRITE_FAILS_ONCE": "1"]
    }

    func testNotificationControlsAreCertified() {
        for size in AXTypeSize.allCases {
            pass(size) {
                robot.waitForShell()
                robot.openNotificationInbox()
                robot.waitUntil("the inbox's first page", timeout: 30) {
                    self.robot.inboxRow(titled: "Badge earned").exists
                }
                let loadMore = robot.inboxLoadMore
                robot.scrollUntilHittable(loadMore, "the Load More control")
                certify("Notifications — inbox with Load More")
            }

            // Each check starts from the shell. The first stubbed settings write
            // fails regardless of the preference, so exercise Retry with the
            // email switch near the top of the form.
            pass(size) {
                robot.waitForShell()
                robot.openNotificationPreferences()
                let email = robot.preferenceSwitch("Email notifications off")
                robot.scrollUntilHittable(email, "the email switch")
                robot.flip(email, "the email switch")
                // The notice is inserted above the switch, and at AX5 it pushes the
                // switch out of the lazily built form, so the notice comes first and
                // the flipped switch is scrolled back to. The notice normally appears
                // in place; the scroll covers an insertion above the visible rows.
                let retry = app.buttons["Retry syncing notification settings"]
                settle(for: 10) { retry.exists }
                robot.scrollDownUntilHittable(retry, "the not-yet-synced notice's Retry")
                certify("Notifications — not-yet-synced notice with Retry")
                robot.scrollUntilHittable(
                    robot.preferenceSwitch("Email notifications on"),
                    "the email switch, still reading on after the failed write"
                )
            }
        }
        recordNotCertified(
            "Notifications — Announcement pushes switch",
            reason: "the switch measured 63×28 pt at standard and AX5 sizes. The focus-order rule reported "
                + "the switch before the megaphone image, which is visually to the left at standard and above at AX5. "
                + "NotificationSettingsView owns the control. W9 checks hit region and VoiceOver focus order at both sizes."
        )
        recordNotCertified(
            "Notifications — settings with Announcement pushes",
            reason: "the full scrolled form varied its unrelated AX5 switch keys across repeated captures. "
                + "W9 checks focus order and reachability across the whole preferences form."
        )
        certifyAcrossTypeSizes()
    }
}
