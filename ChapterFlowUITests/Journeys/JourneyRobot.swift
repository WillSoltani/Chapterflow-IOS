import XCTest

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
        element.tap()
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

    /// Keeps reading forward until `condition` holds, up to `maxSwipes`.
    ///
    /// Bounded by construction: it fails on exhaustion rather than looping, and
    /// each iteration is a user action, not a wait.
    func readForward(
        until description: String,
        maxSwipes: Int = 14,
        file: StaticString = #file,
        line: UInt = #line,
        condition: () -> Bool
    ) {
        let content = app.scrollViews.firstMatch
        waitUntil("the reader's scroll surface to be ready", file: file, line: line) {
            content.exists && content.isHittable && self.positionScrubber.exists
        }
        for _ in 0..<maxSwipes {
            if condition() { return }
            dragContentUp()
        }
        XCTAssertTrue(
            condition(),
            "Exhausted \(maxSwipes) scrolls without ever reaching: " + description,
            file: file,
            line: line
        )
    }

    /// One controlled upward drag inside the reading column.
    ///
    /// Deliberately not `XCUIElement.swipeUp()`. That flicks from the scroll
    /// view's centre, which on this layout sits at the reader's own control bar,
    /// and was observed to leave the reader's position untouched. This drag is
    /// anchored in the text band between the progress bar and the toolbar —
    /// where a reader's thumb actually goes.
    private func dragContentUp() {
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

    // MARK: - Shell

    func waitForShell(file: StaticString = #file, line: UInt = #line) {
        waitUntil("the tab shell to appear", timeout: 60, file: file, line: line) {
            self.app.tabBars.firstMatch.exists
        }
    }
}
