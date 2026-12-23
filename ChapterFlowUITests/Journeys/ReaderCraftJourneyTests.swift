import XCTest

/// WP-READER-03 — the reading surface's craft, on the device, through the
/// controls a reader actually touches.
///
/// Two claims live here, and neither can be made anywhere else in this
/// repository:
///
/// 1. **Tap-centre is immersion, and immersion empties the page.**
///    `ReaderTapZoneTests` grades the rule, `ReaderImmersionChromeTests` grades
///    what the composition builds in each chrome state, and
///    `ReaderCraftSnapshotTests` proves the two states are two different
///    pictures. None of them proves a *finger* on the middle of the page reaches
///    that rule: the gesture, the coordinate space it reports in, and the column
///    width the zone is computed against are all things only a running app has —
///    and none of them can see the real navigation bar, status bar and progress
///    line leave a real screen together.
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
    /// Three separate promises are asserted, in both directions, because
    /// immersion has been broken by keeping any one of them while dropping
    /// another:
    ///
    /// 1. **The controls go.** The position scrubber lives in the reader's
    ///    toolbar; it is the control immersion removes.
    /// 2. **The progress chrome goes too.** DESIGN_LANGUAGE_SPEC §Reader hides
    ///    *"chrome (nav bar, progress, controls)"* and shows the progress line
    ///    *"while chrome visible"*. Until WP-READER-03 round 3 the reader hid
    ///    the navigation bar, the status bar and the toolbar and left the
    ///    progress line drawn over the page — and no lane in the repository
    ///    could see it, this one included, because every one of them read the
    ///    toolbar. Asserted **separately** from the scrubber rather than folded
    ///    into ``JourneyRobot/isChromeVisible``: on the negative side a
    ///    conjunction is satisfied by either half leaving, which is the defect.
    /// 3. **There is a way back.** Immersion with no way out would satisfy the
    ///    first two while breaking the app.
    ///
    /// Each is asserted present before the tap as well as absent after it, so a
    /// reader that never drew the chrome at all cannot pass by never having it.
    func testTappingTheCentreOfThePageEntersAndLeavesImmersion() throws {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        XCTAssertTrue(robot.isChromeVisible, "the reader opened without its chrome")
        XCTAssertTrue(
            robot.progressChrome.exists,
            "the reader opened with no progress line at all, so losing it in immersion proves nothing"
        )

        robot.tapPageCentre()
        robot.waitUntil("the reading chrome to hide") {
            !self.robot.isChromeVisible
        }
        robot.waitUntil("the progress line to leave the page with the rest of the chrome") {
            !self.robot.progressChrome.exists
        }
        robot.waitUntil("the way out of immersion to be offered") {
            self.robot.immersionExitControl.exists
        }

        robot.tapPageCentre()
        robot.waitUntil("the reading chrome to come back") {
            self.robot.isChromeVisible
        }
        robot.waitUntil("the progress line to come back with the rest of the chrome") {
            self.robot.progressChrome.exists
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

    // MARK: - The controls at the largest text size

    /// At AX5 the reader opens with at least a quarter of the reading column
    /// clear of its floating controls, and still has it when the chapter-end
    /// panel is offered, so there is always a page to read, to scroll and to
    /// turn. Both draw over the page and take the touches that land on them.
    func testTheControlsLeaveThePageInReachAtTheLargestTextSize() throws {
        app.launchArguments = AXTypeSize.ax5.launchArguments
        app.terminate()
        app.launch()
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.waitUntil("Book Detail's primary action to be laid out") {
            self.robot.detailPrimaryAction.exists
        }
        for _ in 0..<4 where !robot.detailPrimaryAction.isHittable {
            app.scrollViews.firstMatch.swipeUp()
        }
        robot.startReading()
        XCTAssertTrue(robot.isChromeVisible, "the reader opened without its chrome")

        assertAQuarterOfThePageIsUncovered(by: "the reader's controls")

        robot.switchToPaginatedReading()
        let quizCTA = app.buttons["Take the quiz for this chapter"]
        for page in 1..<5 {
            robot.waitUntil("page \(page) to be on screen") {
                self.robot.pageIndicator(reporting: page).exists
            }
            robot.turnPageForward()
        }
        robot.waitUntil("the chapter-end panel to be offered at rest") {
            quizCTA.exists && quizCTA.isHittable
        }
        assertAQuarterOfThePageIsUncovered(by: "the chapter-end panel")
    }

    private func assertAQuarterOfThePageIsUncovered(by chrome: String, line: UInt = #line) {
        let page = robot.uncoveredPageFrame
        XCTAssertGreaterThanOrEqual(
            page.height,
            robot.readingColumnHeight / 4,
            "\(chrome) leaves only \(AccessibilityRules.rect(page)) of the page uncovered",
            line: line
        )
    }

    // MARK: - Annotations across reading modes

    func testHighlightMadeInScrollModeAppearsInPageMode() {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        guard robot.waitUntil("the reader to open in scroll mode", {
            self.robot.switchToPagesButton.exists
        }) else { return }
        robot.selectReaderTone("Direct")
        robot.highlightReaderParagraph()
        // Switching tone exposes the highlight through the block's own badge.
        robot.selectReaderTone("Gentle")
        let badge = robot.highlightBadge(originalTone: "Direct")
        guard robot.waitUntil("the new highlight badge in scroll mode", {
            badge.exists && badge.isHittable
        }) else { return }

        robot.switchToPaginatedReading()
        let paragraph = robot.chapterBlock(JourneyRobot.readerParagraph)
        robot.waitUntil("the annotated paragraph and its highlight badge on a rendered page") {
            self.robot.pageIndicator(reporting: 1).exists
                && paragraph.exists && paragraph.isHittable && badge.exists && badge.isHittable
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
