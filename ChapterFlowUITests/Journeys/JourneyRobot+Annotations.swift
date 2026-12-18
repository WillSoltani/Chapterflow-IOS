import XCTest

/// The reader's annotation surface: the block context menu, the note editor and
/// the highlights list — including the list's own "jump to this note", which is
/// one of the four product paths that are supposed to move the read position.
///
/// Split out of ``JourneyRobot``; the waiting and budget vocabulary these
/// helpers are built from lives in `JourneyRobot.swift`.
extension JourneyRobot {

    /// Opens the block context menu and returns the requested action.
    ///
    /// SwiftUI renders `contextMenu` rows differently across OS versions, so the
    /// action is looked up across the element types it can land in — but always
    /// under one bounded expectation, never a chain of silent fallbacks.
    func contextAction(_ label: String) -> XCUIElement {
        let button = app.buttons[label]
        return button.exists ? button : app.menuItems[label]
    }

    func longPressReaderParagraph(file: StaticString = #filePath, line: UInt = #line) {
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
    func longPressVisibleReaderBlock(file: StaticString = #filePath, line: UInt = #line) {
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

    func selectReaderTone(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let tone = app.buttons["\(title) tone"]
        tap(tone, "the \(title) tone button", file: file, line: line)
        waitUntil("the \(title) tone to be selected", file: file, line: line) {
            tone.exists && tone.isSelected
        }
    }

    func highlightReaderParagraph(file: StaticString = #filePath, line: UInt = #line) {
        longPressReaderParagraph(file: file, line: line)
        waitUntil("the block context menu to offer Highlight", file: file, line: line) {
            self.contextAction("Highlight").exists && self.contextAction("Highlight").isHittable
        }
        contextAction("Highlight").tap()
        waitUntil("the highlight colours to be visible", file: file, line: line) {
            self.contextAction("Yellow").exists && self.contextAction("Yellow").isHittable
        }
        contextAction("Yellow").tap()
        waitUntil("the highlight menu to close", file: file, line: line) {
            !self.contextAction("Yellow").exists && !self.contextAction("Highlight").exists
        }
    }

    func highlightBadge(originalTone: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@ AND label CONTAINS %@",
            "1 highlight in ",
            ", \(originalTone). Tap to switch."
        )).firstMatch
    }

    /// Writes a durable note on a real paragraph — the reader action the exact
    /// resume journey later proves survived a relaunch.
    ///
    /// `body` defaults to this run's unique note, so the row asserted after the
    /// relaunch cannot be one an earlier run left behind.
    func addNote(
        _ body: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let body = body ?? noteBody
        longPressReaderParagraph(file: file, line: line)
        waitUntil("the block context menu to offer Add Note", file: file, line: line) {
            self.contextAction("Add Note").exists && self.contextAction("Add Note").isHittable
        } onTimeout: {
            // Read once the wait has failed, one fact per line, so the failure
            // says whether the reader was still up when the menu never came.
            "Chapter position slider exists: \(self.positionScrubber.exists)\n"
                + "Close reader exists: \(self.app.buttons["Close reader"].exists)"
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
    func openAnnotationsList(file: StaticString = #filePath, line: UInt = #line) {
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

    func closeAnnotationsList(file: StaticString = #filePath, line: UInt = #line) {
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

    /// The annotations-list row for a note body, defaulting to this run's own.
    func noteRow(_ body: String? = nil) -> XCUIElement {
        app.buttons["Note: \(body ?? noteBody)"]
    }

    /// Taps a note in the highlights list, which the list documents as
    /// "Tapping a highlight scrolls the reader to its anchored block"
    /// (`AnnotationsListView`).
    ///
    /// The wait is on the list closing, which is the first half of that promise
    /// and the product's own signal that the row's jump action ran:
    /// `AnnotationsListView` dismisses itself and *then* calls `onJumpToBlock`.
    /// Whether the reader actually moves is the caller's assertion, not this
    /// helper's — see ``ReaderPositionPathsJourneyTests``.
    func jumpToNoteFromAnnotationsList(
        _ body: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        tap(noteRow(body), "the note's row in the annotations list", file: file, line: line)
        waitUntil(
            "the annotations list to close as the reader jumps to the note",
            file: file,
            line: line
        ) {
            !self.app.navigationBars["My Highlights"].exists
        }
    }
}
