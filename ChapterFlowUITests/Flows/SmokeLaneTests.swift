import XCTest

/// Optional smoke lane that hits the REAL ChapterFlow API.
///
/// These tests are **non-blocking**: they skip unless the UI-test runner sees
/// ``CF_REAL_API=1``. They are NOT required for PR merge and do NOT run in the
/// standard CI build; in the full XCUI lane both skip by design.
///
/// ## Usage
///
/// Run them only through the bounded script, with the owner's production
/// configuration (OD-03; never committed, never printed):
///
/// ```bash
/// scripts/ci/live_smoke.sh ~/cf-wt/secrets/Secrets.production.xcconfig
/// ```
///
/// or the manually dispatched `.github/workflows/live-smoke.yml`. The script
/// refuses a template configuration and any `API_BASE_URL` other than
/// `https://app.chapterflow.ca/app/api` before it builds, and fails unless both
/// tests executed and passed with 0 skipped. It passes the flag as
/// `TEST_RUNNER_CF_REAL_API=1`: xcodebuild forwards only `TEST_RUNNER_`-prefixed
/// variables to the UI-test runner (without the prefix), so a bare
/// `CF_REAL_API=1 xcodebuild test ...` never reaches this process, both tests
/// skip, and the run still exits 0.
///
/// Main-actor isolated for the same reason as ``CFUITestCase``: the SDK
/// isolates `XCUIApplication` to the main actor. This lane does not inherit
/// from `CFUITestCase` because it must NOT launch with the stub server, so the
/// annotation is carried explicitly.
@MainActor
final class SmokeLaneTests: XCTestCase {

    // MARK: - Guard

    private func requireRealAPI() throws {
        guard ProcessInfo.processInfo.environment[TestEnv.realAPI] == "1" else {
            throw XCTSkip("Smoke lane disabled. Run scripts/ci/live_smoke.sh, which passes TEST_RUNNER_CF_REAL_API=1.")
        }
    }

    // MARK: - Tests

    func testRealAPIGuestShell() throws {
        try requireRealAPI()

        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }

        enterGuestMode(in: app)
    }

    func testRealCatalogLoads() throws {
        try requireRealAPI()

        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }

        enterGuestMode(in: app)

        // Navigate to Library and verify at least one book card loads.
        let libraryTab = app.tabBars.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'librar'")
        ).firstMatch
        guard libraryTab.waitForExistence(timeout: 5) else {
            XCTFail("Real API smoke: Library tab must be available")
            return
        }
        // As in GuestBrowsingFlowTests, the guest account affordance covers
        // the upper part of the iOS 26 tab-bar hit region.
        libraryTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()

        let catalogRow = app.buttons.matching(
            NSPredicate(format: "label MATCHES %@", ".+, by .+")
        ).firstMatch
        XCTAssertTrue(
            catalogRow.waitForExistence(timeout: 30),
            "Real API smoke: Library should load a book row with a title and author"
        )
    }

    private func enterGuestMode(in app: XCUIApplication) {
        let browse = app.buttons["Continue browsing without creating an account"]
        XCTAssertTrue(browse.waitForExistence(timeout: 30), "Real API smoke must begin from signed-out UI")
        browse.tap()
        XCTAssertTrue(
            app.tabBars.firstMatch.waitForExistence(timeout: 30),
            "Real API smoke: guest shell should appear within 30 seconds"
        )
    }
}
