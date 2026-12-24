import XCTest

/// The reading surface: entering it, reading the position it reports, and the
/// four product paths that are supposed to move that position.
///
/// Split out of ``JourneyRobot`` (which keeps the waiting and budget vocabulary
/// these helpers are built from) so the reader's own vocabulary can grow with
/// the reader.
extension JourneyRobot {

    // MARK: - Detail → Reader

    /// Taps the detail screen's primary action and waits for a *loaded* reader.
    ///
    /// The chapter title is a reader-only string: it is not on the detail screen
    /// or in the catalog, so asserting it proves the reader opened and resolved
    /// its chapter rather than proving a cover was pushed.
    func startReading(file: StaticString = #filePath, line: UInt = #line) {
        tap(detailPrimaryAction, "the detail primary action", file: file, line: line)
        waitUntil("the reader to load its chapter", timeout: 40, file: file, line: line) {
            self.app.staticTexts[JourneyRobot.chapterTitle].exists
                && self.positionScrubber.exists
        }
    }

    /// The reader's own position control (`ChapterScrubberView`), whose
    /// accessibility value is the read percentage the model actually computed.
    var positionScrubber: XCUIElement {
        app.sliders["Chapter position"]
    }

    var positionValue: String {
        (positionScrubber.value as? String) ?? ""
    }

    /// The read percentage the scrubber is currently reporting, as an integer.
    ///
    /// `ChapterScrubberView` publishes `"<n> percent read"`, computed by
    /// `ReaderModel.didScrollToBlock` as `(topBlockIndex + 1) / blockCount` —
    /// so this is the model's own measurement, not the test's.
    var positionPercent: Int {
        Int(positionValue.prefix { $0.isNumber }) ?? 0
    }

    // MARK: - Where the reader has actually been carried to

    /// The reading column: the scrolling surface the chapter's blocks live in.
    ///
    /// Its frame is the reference the block placements below are measured
    /// against, which is what makes them a measurement of *scrolling* rather
    /// than of layout: chrome appearing or hiding moves the column and its
    /// content together.
    var readingColumn: XCUIElement {
        app.scrollViews.firstMatch
    }

    /// The reading column's own height, in the same coordinate space
    /// ``BlockPlacement/offsetBelowColumnTop`` is measured in — so a block is
    /// wholly on screen exactly when `0 <= offsetBelowColumnTop` and
    /// `offsetBelowColumnTop + height <= readingColumnHeight`.
    ///
    /// Zero when the column is not on screen, which is never a height any block
    /// can be inside — a caller cannot mistake an absent column for a pass.
    var readingColumnHeight: CGFloat {
        let column = readingColumn
        return column.exists ? column.frame.height : 0
    }

    /// Where a chapter block has come to rest inside the reading column.
    struct BlockPlacement {
        /// How far below the top of the reading column the block's top edge sits.
        /// Negative once the block has been carried up out of the column.
        let offsetBelowColumnTop: CGFloat
        /// The block's own height — the scale "is this block at the top of the
        /// column?" is judged against, so the bound comes from the content on
        /// screen instead of from a constant chosen to make a test pass.
        let height: CGFloat
    }

    /// Where `blockText` is sitting in the reading column, or `nil` when it or
    /// the column is not on screen.
    ///
    /// Both frames are read in the same pass and in the same coordinate space,
    /// so a toolbar that hides, a sheet that dismisses or a device with
    /// different safe-area insets moves them together and cancels out. Only a
    /// real scroll changes ``BlockPlacement/offsetBelowColumnTop``.
    ///
    /// Returns `nil` rather than failing because it is written to be read from
    /// inside a ``JourneyRobot/waitUntil(_:timeout:file:line:_:)`` condition,
    /// which supplies the bound and the failure: a scroll needs time to settle,
    /// and a single sample taken mid-animation would be a race rather than a
    /// measurement. It is never the last word on its own — every caller is a
    /// bounded expectation that fails when the placement never arrives.
    func placement(of blockText: String) -> BlockPlacement? {
        // `firstMatch` resolves lazily, so an unexpectedly ambiguous query
        // cannot throw inside a wait; these chapter blocks each render once.
        let block = app.staticTexts.matching(identifier: blockText).firstMatch
        let column = readingColumn
        guard block.exists, column.exists else { return nil }
        let blockFrame = block.frame
        guard blockFrame.height > 0 else { return nil }
        return BlockPlacement(
            offsetBelowColumnTop: blockFrame.minY - column.frame.minY,
            height: blockFrame.height
        )
    }

    // MARK: - Reading by scrolling

    /// Reads forward by `swipes` real scrolls, then waits for the model to have
    /// re-derived the read percentage from the block now on top.
    ///
    /// Scrolling, not a programmatic seek: this is the action a reader performs,
    /// and it is what drives `ReaderModel.didScrollToBlock` — the same path that
    /// banks reading time and schedules the durable position write.
    ///
    /// This is the gesture `READER-SCROLL-STALL` used to wedge, which is why the
    /// journeys that call it were skipped. WP-READER-STALL-01 fixed it, and
    /// ``ReaderPositionPathsJourneyTests`` drives this path through a whole
    /// chapter in the committed lane.
    func readForward(
        swipes: Int = 3,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let before = positionValue
        let content = readingColumn
        waitUntil("the reader's scroll surface to be ready", file: file, line: line) {
            content.exists && content.isHittable && self.positionScrubber.exists
        }
        for _ in 0..<swipes { dragContentUp(file: file, line: line) }
        waitUntil(
            "the reader's read percentage to move away from \(before)",
            timeout: 8,
            file: file,
            line: line
        ) {
            !self.positionValue.isEmpty && self.positionValue != before
        }
    }

    /// Keeps reading forward until `condition` holds or the reader stops moving.
    ///
    /// The loop terminates on the **product's own signal**, not on a constant:
    /// it stops once the read percentage has failed to move across
    /// ``stallTolerance`` consecutive drags, which is what "the reader is at the
    /// end of what scrolling can reach" looks like from outside. So a regression
    /// that stops the reader advancing fails here, and a chapter that simply
    /// needs more scrolling gets it.
    ///
    /// The absolute ceiling is derived from the chapter actually loaded
    /// (``measuredBlockCount()`` × ``dragsPerBlockCeiling``), not chosen: it
    /// exists only so a pathological app cannot loop forever, and it sits far
    /// above the ~1 drag per block this content needs.
    ///
    /// The terminal check is a **bounded expectation**, not an immediate read:
    /// the last drag has to be committed by SwiftUI before its effect can be
    /// asserted, and `waitUntil` also dumps the on-screen hierarchy on failure,
    /// so an exhausted journey tells the next reader what it was looking at.
    func readForward(
        until description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) {
        let content = readingColumn
        waitUntil("the reader's scroll surface to be ready", file: file, line: line) {
            content.exists && content.isHittable && self.positionScrubber.exists
        }
        let ceiling = (measuredBlockCount() ?? 40) * Self.dragsPerBlockCeiling
        var lastPosition = positionValue
        var stalledDrags = 0
        var drags = 0

        while drags < ceiling, stalledDrags < Self.stallTolerance {
            if condition() { return }
            guard checkBudget("reading forward towards \(description)", file: file, line: line) else {
                return
            }
            dragContentUp(file: file, line: line)
            drags += 1
            let now = positionValue
            if now == lastPosition {
                stalledDrags += 1
            } else {
                stalledDrags = 0
                lastPosition = now
            }
        }

        waitUntil(
            "\(description) — the reader stopped advancing at \(positionValue) "
                + "after \(drags) scrolls (ceiling \(ceiling))",
            timeout: 8,
            file: file,
            line: line,
            condition
        )
    }

    /// Keeps dragging until the reading column has nothing left to give, and
    /// returns the number of drags that took.
    ///
    /// "Nothing left" is the product's own signal, the same one
    /// ``readForward(until:)`` stops on: the read percentage has not moved
    /// across ``stallTolerance`` consecutive drags. Three drags that change
    /// nothing is a column already pinned at its maximum scroll — which is the
    /// only place the end-of-chapter guarantee can be read, because it is a
    /// statement about where the last block comes to *rest*.
    ///
    /// `ceiling` is the caller's absolute bound on drags, derived from the
    /// chapter actually loaded (see ``measuredBlockCount()``) and taken as an
    /// argument because by the time this is called the read percentage is near
    /// the end of the chapter and can no longer be inverted into a block count.
    /// It exists only so a pathological app cannot drag forever; the journey
    /// budget bounds this too.
    @discardableResult
    func dragToTheEndOfTheColumn(
        ceiling: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Int {
        let content = readingColumn
        waitUntil("the reader's scroll surface to be ready", file: file, line: line) {
            content.exists && content.isHittable && self.positionScrubber.exists
        }
        var lastPosition = positionValue
        var stalledDrags = 0
        var drags = 0

        while drags < ceiling, stalledDrags < Self.stallTolerance {
            guard checkBudget("dragging to the end of the reading column", file: file, line: line) else {
                return drags
            }
            dragContentUp(file: file, line: line)
            drags += 1
            let now = positionValue
            if now == lastPosition {
                stalledDrags += 1
            } else {
                stalledDrags = 0
                lastPosition = now
            }
        }
        return drags
    }

    /// The number of blocks the loaded chapter actually produced.
    ///
    /// Derived from the product's own arithmetic rather than from the fixture:
    /// a chapter opens with block 0 on top, so the first percentage the scrubber
    /// reports is `1 / blockCount`. Reading it back gives every bound in this
    /// file a real relationship to the content on screen instead of a constant.
    /// Returns `nil` before the reader has measured anything.
    func measuredBlockCount() -> Int? {
        let percent = positionPercent
        guard percent > 0 else { return nil }
        return Int((100.0 / Double(percent)).rounded())
    }

    /// Consecutive drags with no position change that mean "this is as far as
    /// scrolling goes". Three, so one dropped frame or one coalesced scroll
    /// event cannot end the loop early.
    static let stallTolerance = 3

    /// Ceiling multiplier for ``readForward(until:)``: at most this many drags
    /// per block of loaded content. One drag covers ~27 % of the screen, which
    /// is more than a block's height in this content, so four is a ceiling
    /// rather than an expectation — the stall detector normally ends the loop
    /// long before it.
    static let dragsPerBlockCeiling = 4

    // Every other way to move this reader was tried and measured, and the
    // results are recorded here because the next reader will try the same ones:
    //
    // - `positionScrubber.adjust(toNormalizedSliderPosition:)` DISMISSES the
    //   reader — the failure dump shows Book Detail with no slider, 2 runs of 2.
    // - Pressing and dragging the slider's TRACK does not move a SwiftUI
    //   `Slider` at all; its drag only starts on the thumb.
    // - Driving `ReaderControlsModel.pendingScrollAnchor` (what the scrubber's
    //   own `onSeek` writes) through a temporary DEBUG control in `ReaderToolbar`
    //   left the read percentage at the opening 4 % for 15 s. That was
    //   `READER-SEEK-DEAD` in docs/PerfBudget.md: the seam worked, the product
    //   did not, so it was a defect and not a missing test affordance. The
    //   control was removed rather than shipped — a control that appears to do
    //   something must actually do it. WP-READER-SEEK-01 fixed the defect; the
    //   seam is still not re-added, because the product path that reaches the
    //   same write with a finger — the highlights list's jump-to-note — is
    //   driveable without one and is measured by
    //   ``ReaderPositionPathsJourneyTests``.
    //
    // None is kept as code: a helper that cannot move the reader is exactly the
    // silent no-op this file exists to forbid.
    //
    // The two product paths that ARE driveable from outside — paging through the
    // chapter, and jumping to a note from the highlights list — are kept as real
    // helpers below and in `JourneyRobot+Annotations.swift`, because a UI test
    // can perform them without any seam at all. Both are measured by
    // ``ReaderPositionPathsJourneyTests``.

    /// One controlled upward drag inside the reading column.
    ///
    /// Deliberately not `XCUIElement.swipeUp()`. That flicks from the scroll
    /// view's centre, which on this layout sits at the reader's own control bar,
    /// and was observed to leave the reader's position untouched. This drag is
    /// anchored in the text band between the progress bar and the toolbar —
    /// where a reader's thumb actually goes.
    private func dragContentUp(file: StaticString = #filePath, line: UInt = #line) {
        guard checkBudget("dragging the reading column up", file: file, line: line) else { return }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18))
        start.press(forDuration: 0.15, thenDragTo: end)
    }

    /// Dismisses the reader through its own Done affordance, which is the exit
    /// path that commits the reader's position, reading time and cursor.
    func closeReader(file: StaticString = #filePath, line: UInt = #line) {
        tap(app.buttons["Close reader"], "the reader's Done button", file: file, line: line)
        waitUntil("the reader to dismiss", file: file, line: line) {
            !self.positionScrubber.exists
        }
    }

    // MARK: - Reading by paging

    /// The reader's own reading-mode toggle, labelled by the mode it switches
    /// *to* (`ReaderToolbar.readingModeButton`).
    var switchToPagesButton: XCUIElement {
        app.buttons["Switch to paginated reading"]
    }

    var switchToScrollButton: XCUIElement {
        app.buttons["Switch to scroll reading"]
    }

    /// Puts the reader into paginated mode through its own control.
    ///
    /// The wait is on the toggle having flipped to offering the *other* mode,
    /// which is the product saying it changed mode — not on the tap having been
    /// delivered.
    func switchToPaginatedReading(file: StaticString = #filePath, line: UInt = #line) {
        tap(switchToPagesButton, "the reader's reading-mode toggle", file: file, line: line)
        waitUntil("the reader to be in paginated mode", file: file, line: line) {
            self.switchToScrollButton.exists
        }
    }

    /// The part of the reading column the reader's floating chrome leaves
    /// uncovered: the whole column while it is hidden, and the band above it
    /// while it is shown.
    ///
    /// The chrome draws on top of the page and takes the touches that land on
    /// it. "Position" is the title of the toolbar's first row, and the other
    /// label is the first row of the chapter-end panel.
    var uncoveredPageFrame: CGRect {
        let column = readingColumn.frame
        let firstRows = [
            app.staticTexts["Position"],
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "Chapter complete — nice work!"))
                .firstMatch,
        ]
        let bottom = firstRows.filter(\.exists).map(\.frame.minY).reduce(column.maxY, min)
        return CGRect(
            x: column.minX,
            y: column.minY,
            width: column.width,
            height: max(0, bottom - column.minY)
        )
    }

    /// Turns one page forward in paginated mode, and says where it swiped.
    ///
    /// A horizontal swipe is what a reader does to a `TabView(.page)`; it does
    /// not touch the scrolling column's layout at all. It is made on the page
    /// and not at the centre of the column or of the app: the controls can cover
    /// both, and a swipe on the controls does not turn a page.
    @discardableResult
    func turnPageForward(file: StaticString = #filePath, line: UInt = #line) -> String {
        guard checkBudget("turning a page forward", file: file, line: line) else {
            return "no swipe: the journey budget was spent"
        }
        return swipePage(fromX: 0.85, toX: 0.15)
    }

    /// One fast horizontal drag at the middle height of ``uncoveredPageFrame``,
    /// between two fractions of its width.
    private func swipePage(fromX: CGFloat, toX: CGFloat) -> String {
        let page = uncoveredPageFrame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func point(_ fraction: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: page.minX + page.width * fraction, dy: page.midY))
        }
        point(fromX).press(
            forDuration: 0.02,
            thenDragTo: point(toX),
            withVelocity: .fast,
            thenHoldForDuration: 0
        )
        return "the uncovered page at \(AccessibilityRules.rect(page))"
    }

    /// The reader's page indicator, when it is reporting `page` (1-based).
    ///
    /// The indicator shows the page paginated reading has **measured** to be in
    /// front of the reader, not the page the pager was last asked for, and is
    /// absent until a page has been measured. So this is the product's own
    /// statement of where the reader is in the chapter — and the only seam-free
    /// way to tell a pager that reported a rendered page apart from one that
    /// reported nothing at all.
    func pageIndicator(reporting page: Int) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Page \(page) of"))
            .firstMatch
    }

    /// Turns one page back in paginated mode.
    ///
    /// Reading backwards is reading, so the reader's measured position has to
    /// follow it back. It is also the honest half of the paging proof: a page
    /// that is no longer on screen must stop claiming the reader, which a
    /// forward-only journey cannot tell apart from every page claiming them.
    func turnPageBackward(file: StaticString = #filePath, line: UInt = #line) {
        guard checkBudget("turning a page back", file: file, line: line) else { return }
        _ = swipePage(fromX: 0.15, toX: 0.85)
    }

    /// A chapter block, by the fixture text it renders. Used to prove which part
    /// of the chapter is actually on screen after a page turn.
    func chapterBlock(_ text: String) -> XCUIElement {
        app.staticTexts[text]
    }
}

// MARK: - WP-READER-03: chrome, themes, and reading size

/// The reading surface's *craft* controls, driven exactly as a reader drives
/// them: a tap on the page, and the reading-appearance sheet the toolbar opens.
///
/// Nothing here reaches for a seam. Immersion is entered by tapping the middle
/// of the page and left the same way; the theme, the typeface and the reading
/// size are changed by tapping the controls in the sheet. That matters because
/// the claim these helpers exist to support — *these settings survive the app
/// being killed* — is only worth anything if the settings were set the way a
/// person sets them.
extension JourneyRobot {

    /// The hint shown in place of the toolbar while the chrome is hidden. Its
    /// presence is the reader saying it is in immersion, and its label is also
    /// the way back out.
    var immersionExitControl: XCUIElement {
        app.buttons["Show reader controls"]
    }

    /// Whether the reading chrome is on screen.
    ///
    /// Judged on the position scrubber, which lives in `ReaderToolbar`: it is
    /// the control immersion removes, and it is the one the position journeys
    /// already read, so "the chrome is up" means the same thing in both files.
    ///
    /// Deliberately **not** widened to also require ``progressChrome``. Callers
    /// assert this both ways, and a conjunction is weaker on the negative side:
    /// `!(toolbar && progress)` is satisfied by either one leaving, which is
    /// exactly the half-done immersion WP-READER-03 round 3 fixed. The two are
    /// asserted separately instead, so each has to be true on its own.
    var isChromeVisible: Bool {
        positionScrubber.exists
    }

    /// The reader's progress chrome — `ReadingProgressBar`, the thin line at the
    /// top of the page with the minutes-left label under it.
    ///
    /// This is the chrome the toolbar does not contain, and it is the piece that
    /// immersion used to leave on screen: DESIGN_LANGUAGE_SPEC §Reader hides
    /// *"chrome (nav bar, progress, controls)"* in immersion and shows the
    /// progress line *"while chrome visible"*, and until round 3 the reader hid
    /// the navigation bar, the status bar and the toolbar and kept drawing this.
    /// No lane could see it — `ReaderCraftSnapshotTests` compares
    /// `ReaderControlSurface`, which the progress chrome is not part of, and
    /// ``isChromeVisible`` reads the toolbar.
    ///
    /// Asked for by identifier rather than by label: the bar's accessibility
    /// label is the read percentage and moves with every block the reader
    /// crosses, so a label query would be matching on a string the product is
    /// busy changing.
    var progressChrome: XCUIElement {
        app.descendants(matching: .any)
            .matching(identifier: "reader-progress-bar")
            .firstMatch
    }

    /// Taps the middle of the reading page — `ReaderTapZone.center`.
    ///
    /// `dy: 0.45` is the same band `dragContentUp` uses: text, below the
    /// progress bar and above the toolbar, where a reader's thumb rests.
    func tapPageCentre(file: StaticString = #filePath, line: UInt = #line) {
        guard checkBudget("tapping the centre of the reading page", file: file, line: line) else {
            return
        }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
    }

    /// Taps near the leading edge of the reading page — `ReaderTapZone.leading`.
    func tapPageLeadingEdge(file: StaticString = #filePath, line: UInt = #line) {
        guard checkBudget("tapping the edge of the reading page", file: file, line: line) else {
            return
        }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.45)).tap()
    }

    // MARK: - The reading-appearance sheet

    var appearanceSheetButton: XCUIElement {
        app.buttons["Reading appearance"]
    }

    func themeOption(_ displayName: String) -> XCUIElement {
        app.buttons["\(displayName) theme"]
    }

    func typefaceOption(_ displayName: String) -> XCUIElement {
        app.buttons["\(displayName) typeface"]
    }

    var increaseFontSizeButton: XCUIElement {
        app.buttons["Increase font size"]
    }

    /// Opens the reading-appearance sheet from the reader's own toolbar.
    func openReadingAppearance(file: StaticString = #filePath, line: UInt = #line) {
        tap(appearanceSheetButton, "the reading-appearance button", file: file, line: line)
        waitUntil("the reading-appearance sheet to open", file: file, line: line) {
            self.themeOption("Sepia").exists && self.themeOption("Sepia").isHittable
        }
    }

    /// Dismisses the sheet by tapping the dimmed area above it, which is how a
    /// person closes a detented sheet that has no Done button.
    ///
    /// Deliberately not a downward drag from inside the sheet: the panel scrolls
    /// (it has to, or its last control is clipped at accessibility text sizes),
    /// so a drag that starts inside it scrolls the content instead of moving the
    /// sheet. The tap lands well above any detent this sheet offers.
    func closeReadingAppearance(file: StaticString = #filePath, line: UInt = #line) {
        guard checkBudget("closing the reading-appearance sheet", file: file, line: line) else {
            return
        }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        waitUntil("the reading-appearance sheet to close", file: file, line: line) {
            !self.themeOption("Sepia").exists
        }
    }

    /// Presses "Increase font size" until the control disables itself, and
    /// returns how many presses that took.
    ///
    /// The largest step is a **terminal, observable** state: `FontSizeStep` has
    /// a last case and the panel disables the control on it. That is what makes
    /// "the reading size survived the relaunch" assertable from outside without
    /// a seam — there is no other way to read the current step, because the step
    /// dots are (correctly) hidden from the accessibility tree as decoration.
    @discardableResult
    func increaseFontSizeToTheLargestStep(
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Int {
        var presses = 0
        // `FontSizeStep` has six cases, so five presses reach the last one from
        // the first. Eight is a ceiling, not an expectation — the loop ends on
        // the product's own signal (the control disabling itself).
        while presses < 8, increaseFontSizeButton.isEnabled {
            guard checkBudget("increasing the reading size", file: file, line: line) else {
                return presses
            }
            increaseFontSizeButton.tap()
            presses += 1
        }
        waitUntil(
            "the reading size to reach its largest step (\(presses) presses)",
            file: file,
            line: line
        ) {
            !self.increaseFontSizeButton.isEnabled
        }
        return presses
    }
}
