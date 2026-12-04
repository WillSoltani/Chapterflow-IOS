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
/// `NotificationsJourneyTests` reaches them: Notification Settings with its
/// Announcement pushes switch, the not-yet-synced notice with Retry (the stub
/// fails the first settings write), and the inbox with Load More (the stub
/// serves two pages).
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
                robot.waitUntil("the email switch to read on", timeout: 30) {
                    self.robot.preferenceSwitch("Email notifications on").exists
                }
                let retry = app.buttons["Retry syncing notification settings"]
                robot.scrollDownUntilHittable(retry, "the not-yet-synced notice's Retry")
                certify("Notifications — not-yet-synced notice with Retry")
            }

            pass(size) {
                robot.waitForShell()
                robot.openNotificationPreferences()
                let announcements = robot.preferenceSwitch("Announcement pushes off")
                let footer = app.staticTexts[
                    "Covers announcement pushes only, such as news about ChapterFlow. Off unless you turn it on."
                ]
                robot.scrollUntilHittable(footer, "the last section's footer")
                app.swipeUp()
                var previous = CGRect.null
                robot.waitUntil("the Announcement pushes section to settle") {
                    guard announcements.exists, announcements.isHittable, footer.exists else { return false }
                    let frame = footer.frame
                    defer { previous = frame }
                    return !frame.isEmpty && frame == previous
                }
                certify("Notifications — Announcement pushes switch", of: announcements)
            }
        }
        recordNotCertified(
            "Notifications — settings with Announcement pushes",
            reason: "the full scrolled form varied its unrelated AX5 switch keys across repeated captures. "
                + "The Announcement pushes switch is measured separately at both sizes. "
                + "W9 checklist: inspect focus order and reachability across the whole preferences form."
        )
        certifyAcrossTypeSizes()
    }
}
