import XCTest

/// WP-READER-03 — the reading surface's craft, on the device, through the
/// controls a reader actually touches.
///
/// Two claims live here, and neither can be made anywhere else in this
/// repository:
///
/// 1. **Tap-centre is immersion.** `ReaderTapZoneTests` grades the rule and
///    `ReaderCraftSnapshotTests` proves the two chrome states are two different
///    pictures. Neither proves a *finger* on the middle of the page reaches that
///    rule: the gesture, the coordinate space it reports in, and the column
///    width the zone is computed against are all things only a running app has.
/// 2. **The reader's appearance survives the app being killed.** Persistence is
///    unit-tested against the store, and a store test cannot see the wiring: a
///    panel that wrote to one owner while the page read from another passes
///    every unit test and loses the reader's theme on every launch. This kills
///    the process and asks the app what it opens with.
///
/// Both journeys drive the product's own controls end to end — tap the page,
/// open the reader's appearance sheet, tap Sepia, press the size control until
/// it disables itself — with no seam, no launch argument, and no debug hook.
@MainActor
final class ReaderCraftJourneyTests: JourneyTestCase {

    // MARK: - Immersion

    /// Tapping the middle of the page hides the chrome, and tapping again brings
    /// it back.
    ///
    /// The assertion is on the position scrubber, which lives in the reader's
    /// toolbar: it is the control immersion removes. The exit hint is asserted
    /// alongside it because "the chrome is gone" and "there is a way back" are
    /// two different promises, and immersion with no way out would satisfy the
    /// first while breaking the app.
    func testTappingTheCentreOfThePageEntersAndLeavesImmersion() throws {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        XCTAssertTrue(robot.isChromeVisible, "the reader opened without its chrome")

        robot.tapPageCentre()
        robot.waitUntil("the reading chrome to hide") {
            !self.robot.isChromeVisible
        }
        robot.waitUntil("the way out of immersion to be offered") {
            self.robot.immersionExitControl.exists
        }

        robot.tapPageCentre()
        robot.waitUntil("the reading chrome to come back") {
            self.robot.isChromeVisible
        }
    }

    /// And the rule that keeps immersion from being a room with no door: from
    /// inside it, a tap at the *edge* of the page — the band that merely toggles
    /// the toolbar while the chrome is up — still gets the reader out.
    func testATapAtTheEdgeStillLeavesImmersion() throws {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        robot.tapPageCentre()
        robot.waitUntil("the reading chrome to hide") {
            !self.robot.isChromeVisible
        }

        robot.tapPageLeadingEdge()
        robot.waitUntil("an edge tap to bring the chrome back") {
            self.robot.isChromeVisible
        }
    }

    // MARK: - Durable appearance

    /// A theme, a typeface and a reading size chosen in one launch are what the
    /// reader opens with in the next one.
    ///
    /// The relaunch is a real process kill (``JourneyTestCase/relaunchApp()``),
    /// and it deliberately drops the account-reset seam — resetting here would
    /// wipe the very state this journey exists to interrogate and the test would
    /// pass against an app that persists nothing.
    ///
    /// Reading size is asserted through the size control **disabling itself** at
    /// the largest step. That is the only reading of the current step available
    /// from outside: the step dots are hidden from the accessibility tree as
    /// decoration, correctly, and adding a seam to read them would be adding a
    /// test hook to a shipping surface.
    func testTheReaderOpensWithTheThemeTypefaceAndSizeItWasLeftIn() throws {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        robot.openReadingAppearance()
        XCTAssertFalse(
            robot.themeOption("Sepia").isSelected,
            "the reader already opened on Sepia, so choosing it proves nothing"
        )

        robot.tap(robot.themeOption("Sepia"), "the Sepia theme option")
        robot.waitUntil("Sepia to become the selected theme") {
            self.robot.themeOption("Sepia").isSelected
        }

        robot.tap(robot.typefaceOption("Modern"), "the Modern typeface option")
        robot.waitUntil("Modern to become the selected typeface") {
            self.robot.typefaceOption("Modern").isSelected
        }

        let presses = robot.increaseFontSizeToTheLargestStep()
        XCTAssertGreaterThan(
            presses,
            0,
            "the reading size was already at its largest step, so nothing was changed"
        )

        robot.closeReadingAppearance()
        robot.closeReader()

        relaunchApp()

        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()
        robot.openReadingAppearance()

        XCTAssertTrue(
            robot.themeOption("Sepia").isSelected,
            "the reader lost the theme it was left in"
        )
        XCTAssertTrue(
            robot.typefaceOption("Modern").isSelected,
            "the reader lost the typeface it was left in"
        )
        XCTAssertFalse(
            robot.increaseFontSizeButton.isEnabled,
            "the reader lost the reading size it was left in"
        )
        robot.closeReadingAppearance()
    }
}
