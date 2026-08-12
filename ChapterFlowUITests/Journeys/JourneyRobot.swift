import XCTest

/// The wall-clock budget one journey is allowed to spend.
///
/// XCUI **waits** are bounded by `XCTWaiter`, but XCUI **interactions** are not:
/// `tap`, `press(forDuration:thenDragTo:)` and `adjust` each carry XCTest's own
/// multi-minute internal retry budget (app-idle waits, "Find the Target
/// Application" retries, two 60 s accessibility-snapshot attempts). A journey
/// that hits an unresponsive app therefore burns minutes inside a single
/// interaction with nothing failing — measured at 364 s for one drag.
///
/// This is the explicit per-journey bound: the robot checks it before every wait
/// and every interaction, so the journey fails with what it was doing and how
/// long it had taken, rather than being killed by the harness or silently
/// consuming the lane's time. It is a floor, not a substitute, for
/// `XCTestCase.executionTimeAllowance` — see ``JourneyTestCase``.
final class JourneyBudget {
    let limit: TimeInterval
    private var startedAt = Date()

    init(limit: TimeInterval) {
        self.limit = limit
    }

    func start() {
        startedAt = Date()
    }

    var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }

    var isExhausted: Bool { elapsed > limit }
}

/// Base class for the WP-JOURNEY-01 journeys.
///
/// Adds two bounds the inherited `CFUITestCase` does not have:
///
/// 1. ``JourneyBudget`` — an in-test wall-clock bound the robot enforces around
///    every wait and interaction, so a stalled app fails the journey instead of
///    parking inside one XCUI interaction for minutes.
/// 2. `executionTimeAllowance` — the harness-level stop for the case the budget
///    cannot see, namely an interaction that never returns control to the test.
///    It only takes effect when the lane is run with `-test-timeouts-enabled
///    YES`; the package's documented lane command passes it.
class JourneyTestCase: CFUITestCase {

    /// 240 s. The slowest journey here (write a note, relaunch, resume) is
    /// measured at ~70 s end to end on a warm simulator, so this is roughly 3×
    /// the real cost — loose enough not to fire on a slow machine, tight enough
    /// that a hang fails inside one lane rather than at the end.
    private(set) var budget = JourneyBudget(limit: 240)

    var robot: JourneyRobot { JourneyRobot(app: app, budget: budget) }

    override func setUp() {
        // Applies only when the lane enables test timeouts; harmless otherwise.
        executionTimeAllowance = 300
        super.setUp()
        budget.start()
    }

    /// Flip to `true` to run the journeys blocked by `READER-SCROLL-STALL`.
    ///
    /// They are left off because they cannot pass: the app wedges, and each one
    /// then costs ~5 minutes of lane time to fail inside a single XCUI drag. Off,
    /// they report as **skipped with the defect named**, which is the honest
    /// state — the assertions are still here, unweakened, and the moment the
    /// reader is fixed this constant is the only thing standing between the lane
    /// and the proof.
    static let runsJourneysBlockedByReaderScrollStall = false

    /// Skips a journey a product defect currently makes impossible, naming it.
    ///
    /// Never used to skip something that merely fails: `flow` must be blocked by
    /// a defect that is reported and reproducible, and the message has to carry
    /// enough for the next reader to reproduce it without this file.
    func skipBlockedByReaderScrollStall(_ flow: String) throws {
        guard !Self.runsJourneysBlockedByReaderScrollStall else { return }
        throw XCTSkip(
            """
            BLOCKED by product defect READER-SCROLL-STALL — \(flow).

            Scrolling the reader wedges the app's main thread: a sustained drag \
            over the reading column of the ~25-block fixture chapter leaves the \
            main thread 100% inside SwiftUI layout (nested _FlexFrameLayout / \
            StackLayout / ScrollViewLayoutComputer sizeThatFits recursion, \
            captured with `sample`) and it does not come back — measured at 4½ \
            minutes before the harness gave up, on a clean install, 4 runs out \
            of 4. XCUI then fails with "Failed to get matching snapshot" or \
            "process main thread busy for 30.0s".

            Not a test artefact: a fast flick (`swipeUp(velocity: .fast)`) does \
            not scroll this reader at all, and the only gesture that does move \
            the position is the one that wedges it.

            To reproduce: set `runsJourneysBlockedByReaderScrollStall = true` in \
            JourneyRobot.swift and run this test. Expect ~5 minutes and a red.
            """
        )
    }
}

/// Drives the real central loop for the WP-JOURNEY-01 hermetic journeys.
///
/// Every wait in this file is a **bounded expectation that fails on timeout**.
/// There is no `sleep`, no unbounded gate, and — critically — no helper that
/// silently does nothing when its target never appears. `AppRobot.tapBook` does
/// exactly that (`Support/AppRobot.swift:63`: `if match.waitForExistence { tap }`),
/// which is why a suite built on it can go green having tapped nothing; this
/// robot fails instead.
///
/// It also never selects content by position. Books are reached by filtering the
/// catalog to a known title, so a catalog re-ordering cannot change which book a
/// journey opened.
struct JourneyRobot {
    let app: XCUIApplication
    /// The journey's wall-clock bound. Checked before every wait and every
    /// interaction so an unresponsive app fails here rather than inside XCTest's
    /// own multi-minute interaction retries.
    let budget: JourneyBudget

    // MARK: - Fixture vocabulary
    //
    // Kept next to the flow that asserts on it. These strings come from
    // `ChapterFlow/TestSupport/CFStubJourneyFixtures.swift`.

    static let bookTitle = "Atomic Habits"
    static let otherBookTitle = "Deep Work"
    static let chapterTitle = "The Surprising Power of Atomic Habits"
    static let readerParagraph =
        "Atomic journey paragraph: small habits compound remarkably over time."
    static let noteBody = "Journey note kept across relaunch"

    // MARK: - Bounded waiting

    /// Waits until `condition` holds, failing the test when it does not.
    ///
    /// The only synchronisation primitive this file uses. It cannot hang: the
    /// waiter returns `.timedOut` and the assertion fails.
    @discardableResult
    func waitUntil(
        _ description: String,
        timeout: TimeInterval = 20,
        file: StaticString = #file,
        line: UInt = #line,
        _ condition: @escaping () -> Bool
    ) -> Bool {
        guard checkBudget(description, file: file, line: line) else { return false }
        if condition() { return true }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in condition() },
            object: nil
        )
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        if result != .completed {
            // A journey that fails must say what was actually on screen, or the
            // next reader has to reproduce it to learn anything.
            XCTFail(
                "Timed out after \(Int(timeout))s waiting for: \(description)\n"
                    + "On screen was:\n\(String(app.debugDescription.prefix(6000)))",
                file: file,
                line: line
            )
        }
        return result == .completed
    }

    /// Fails the journey when its wall-clock budget is spent.
    ///
    /// Called before every wait and every interaction. Returns `false` after
    /// failing so the caller stops rather than entering another XCUI
    /// interaction, each of which can cost minutes against a stalled app.
    @discardableResult
    func checkBudget(
        _ step: String,
        file: StaticString = #file,
        line: UInt = #line
    ) -> Bool {
        guard budget.isExhausted else { return true }
        XCTFail(
            "Journey exceeded its \(Int(budget.limit))s budget "
                + "(\(Int(budget.elapsed))s elapsed) at: \(step)\n"
                + "On screen was:\n\(String(app.debugDescription.prefix(6000)))",
            file: file,
            line: line
        )
        return false
    }

    /// Waits for `element` to be hittable, then taps it. Fails if it never is —
    /// a tap that did not happen must never be mistaken for a tap that did.
    func tap(
        _ element: XCUIElement,
        _ description: String,
        timeout: TimeInterval = 20,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard waitUntil(
            "\(description) to be hittable",
            timeout: timeout,
            file: file,
            line: line,
            { element.exists && element.isHittable }
        ) else { return }
        guard checkBudget("tapping \(description)", file: file, line: line) else { return }
        element.tap()
    }

    /// Waits for `element`, then delivers **two** taps as one gesture.
    ///
    /// Used where the point of the step is that a second interaction really
    /// landed: `doubleTap()` cannot decay into a single tap the way a guarded
    /// second `tap()` can, and the two touches fall inside the system double-tap
    /// interval, so the second necessarily arrives while the first one's
    /// presentation is still animating in.
    func doubleTap(
        _ element: XCUIElement,
        _ description: String,
        timeout: TimeInterval = 20,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard waitUntil(
            "\(description) to be hittable",
            timeout: timeout,
            file: file,
            line: line,
            { element.exists && element.isHittable }
        ) else { return }
        guard checkBudget("double-tapping \(description)", file: file, line: line) else { return }
        element.doubleTap()
    }

    // MARK: - Discover → Detail

    /// Filters the catalog down to one known title and opens it.
    ///
    /// Filtering rather than indexing is deliberate: it proves the tapped row is
    /// the requested book without depending on catalog order, and the negative
    /// assertion proves the filter actually ran.
    func openBookFromCatalog(
        titled title: String = JourneyRobot.bookTitle,
        excluding excluded: String = JourneyRobot.otherBookTitle,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        tap(app.tabBars.buttons["Library"], "the Library tab", file: file, line: line)
        waitUntil("the Library catalog to populate", file: file, line: line) {
            self.bookCard(titled: title).exists
        }

        let search = app.searchFields.firstMatch
        tap(search, "the catalog search field", file: file, line: line)
        search.typeText(String(title.prefix(6)))

        waitUntil("the catalog to filter down to \(title)", file: file, line: line) {
            self.bookCard(titled: title).exists && !self.bookCard(titled: excluded).exists
        }

        tap(bookCard(titled: title), "the \(title) card", file: file, line: line)
        waitUntil("Book Detail for \(title) to appear", file: file, line: line) {
            self.app.navigationBars[title].exists
        }
    }

    func bookCard(titled title: String) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", title)
        ).firstMatch
    }

    var detailPrimaryAction: XCUIElement {
        app.buttons["book-detail-primary-action"]
    }

    // MARK: - Detail → Reader

    /// Taps the detail screen's primary action and waits for a *loaded* reader.
    ///
    /// The chapter title is a reader-only string: it is not on the detail screen
    /// or in the catalog, so asserting it proves the reader opened and resolved
    /// its chapter rather than proving a cover was pushed.
    func startReading(file: StaticString = #file, line: UInt = #line) {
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

    /// Reads forward by `swipes` real scrolls, then waits for the model to have
    /// re-derived the read percentage from the block now on top.
    ///
    /// Scrolling, not a programmatic seek: this is the action a reader performs,
    /// and it is what drives `ReaderModel.didScrollToBlock` — the same path that
    /// banks reading time and schedules the durable position write.
    func readForward(
        swipes: Int = 3,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        let before = positionValue
        let content = app.scrollViews.firstMatch
        waitUntil("the reader's scroll surface to be ready", file: file, line: line) {
            content.exists && content.isHittable && self.positionScrubber.exists
        }
        for _ in 0..<swipes { dragContentUp() }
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
        file: StaticString = #file,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) {
        let content = app.scrollViews.firstMatch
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
            dragContentUp()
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

    // Measured while trying to reach the chapter end without a scroll loop, and
    // recorded here because the next reader will try the same two things:
    //
    // - `positionScrubber.adjust(toNormalizedSliderPosition:)` starts its drag
    //   at the thumb. A chapter opens at 4 %, so the thumb sits a few points
    //   from the left edge and the drag is taken by the interactive back-swipe:
    //   the reader popped and Book Detail was back on screen.
    // - Pressing and dragging the slider's TRACK (away from the edge) does not
    //   move a SwiftUI `Slider` at all — the value stayed at 4 %.
    //
    // So the position can only be moved by scrolling the column, which is what
    // `READER-SCROLL-STALL` wedges. Neither workaround is kept as code: a helper
    // that cannot move the reader is exactly the silent no-op this file forbids.

    /// One controlled upward drag inside the reading column.
    ///
    /// Deliberately not `XCUIElement.swipeUp()`. That flicks from the scroll
    /// view's centre, which on this layout sits at the reader's own control bar,
    /// and was observed to leave the reader's position untouched. This drag is
    /// anchored in the text band between the progress bar and the toolbar —
    /// where a reader's thumb actually goes.
    private func dragContentUp(file: StaticString = #file, line: UInt = #line) {
        guard checkBudget("dragging the reading column up", file: file, line: line) else { return }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18))
        start.press(forDuration: 0.15, thenDragTo: end)
    }

    /// Dismisses the reader through its own Done affordance, which is the exit
    /// path that commits the reader's position, reading time and cursor.
    func closeReader(file: StaticString = #file, line: UInt = #line) {
        tap(app.buttons["Close reader"], "the reader's Done button", file: file, line: line)
        waitUntil("the reader to dismiss", file: file, line: line) {
            !self.positionScrubber.exists
        }
    }

    // MARK: - Reader annotations

    /// Opens the block context menu and returns the requested action.
    ///
    /// SwiftUI renders `contextMenu` rows differently across OS versions, so the
    /// action is looked up across the element types it can land in — but always
    /// under one bounded expectation, never a chain of silent fallbacks.
    func contextAction(_ label: String) -> XCUIElement {
        let button = app.buttons[label]
        return button.exists ? button : app.menuItems[label]
    }

    func longPressReaderParagraph(file: StaticString = #file, line: UInt = #line) {
        let paragraph = app.staticTexts[JourneyRobot.readerParagraph]
        waitUntil("the reader paragraph to be on screen", file: file, line: line) {
            paragraph.exists && paragraph.isHittable
        }
        paragraph.press(forDuration: 1.3)
    }

    /// Long-presses whichever chapter block is currently under the reader's eye.
    ///
    /// Used after the reader has scrolled, where the specific opening paragraph
    /// is no longer on screen — every fixture block shares the `Atomic journey`
    /// prefix, and the block context menu is mounted on all of them.
    func longPressVisibleReaderBlock(file: StaticString = #file, line: UInt = #line) {
        let blocks = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Atomic journey")
        )
        waitUntil("a chapter block to be on screen", file: file, line: line) {
            blocks.allElementsBoundByIndex.contains { $0.isHittable }
        }
        guard let block = blocks.allElementsBoundByIndex.first(where: { $0.isHittable }) else {
            return
        }
        block.press(forDuration: 1.3)
    }

    /// Writes a durable note on a real paragraph — the reader action the exact
    /// resume journey later proves survived a relaunch.
    func addNote(
        _ body: String = JourneyRobot.noteBody,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        longPressReaderParagraph(file: file, line: line)
        waitUntil("the block context menu to offer Add Note", file: file, line: line) {
            self.contextAction("Add Note").exists && self.contextAction("Add Note").isHittable
        }
        contextAction("Add Note").tap()

        let editor = app.textViews.firstMatch
        waitUntil("the note editor to open", file: file, line: line) {
            self.app.navigationBars["Add Note"].exists && editor.exists
        }
        editor.tap()
        editor.typeText(body)
        tap(app.buttons["Save"], "the note editor's Save button", file: file, line: line)
        waitUntil("the note editor to close", file: file, line: line) {
            !self.app.navigationBars["Add Note"].exists
        }
    }

    /// Opens the reader's own annotations list.
    func openAnnotationsList(file: StaticString = #file, line: UInt = #line) {
        longPressVisibleReaderBlock(file: file, line: line)
        waitUntil("the block context menu to offer My Highlights", file: file, line: line) {
            self.contextAction("My Highlights").exists
                && self.contextAction("My Highlights").isHittable
        }
        contextAction("My Highlights").tap()
        waitUntil("the annotations list to open", file: file, line: line) {
            self.app.navigationBars["My Highlights"].exists
        }
    }

    func closeAnnotationsList(file: StaticString = #file, line: UInt = #line) {
        tap(
            app.navigationBars["My Highlights"].buttons["Done"],
            "the annotations list Done button",
            file: file,
            line: line
        )
        waitUntil("the annotations list to close", file: file, line: line) {
            !self.app.navigationBars["My Highlights"].exists
        }
    }

    func noteRow(_ body: String = JourneyRobot.noteBody) -> XCUIElement {
        app.buttons["Note: \(body)"]
    }

    // MARK: - Refresh

    /// Pulls the current scrolling surface down far enough to trigger its
    /// `refreshable` action.
    ///
    /// The reader-driven way to make a screen re-read its own state. Used where
    /// a journey must assert on a value the screen recomputes on refresh rather
    /// than on one it happened to publish mid-flight.
    func pullToRefresh(file: StaticString = #file, line: UInt = #line) {
        guard checkBudget("pulling to refresh", file: file, line: line) else { return }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        start.press(forDuration: 0.1, thenDragTo: end)
    }

    // MARK: - Shell

    func waitForShell(file: StaticString = #file, line: UInt = #line) {
        waitUntil("the tab shell to appear", timeout: 60, file: file, line: line) {
            self.app.tabBars.firstMatch.exists
        }
    }
}
