import XCTest

/// WP-JOURNEY-01 — relaunch and **exact** resume.
///
/// The end-to-end proof of the durability work the preceding packages built:
/// READTIME-01 / READER-02 (position commit on every exit path), NOTE-02 and
/// SYNC-03 (the note is journaled, not held in memory), REVIEW-01 (the write
/// settles rather than being inferred).
///
/// The assertion is exactness, not presence. "The app relaunched and a reader
/// opened" is worth nothing; what is asserted is that the reader comes back at
/// the *same* book and the *same* chapter with the work the user did still
/// there, and — in the second test — at the *same* read position.
///
/// The two halves are separate tests on purpose, and **both run**. The position
/// half used to be skipped: it reached its mid-chapter position by dragging the
/// reading column, and that gesture wedged the app (`READER-SCROLL-STALL`,
/// fixed by WP-READER-STALL-01). It now gets there by
/// jumping to a note from the highlights list — a product path a finger can
/// drive, proved end to end by ``ReaderPositionPathsJourneyTests`` — so the
/// assertion runs against the fixed position signal instead of waiting on a
/// performance defect it was never about. Splitting kept it whole and
/// unweakened while it was blocked; running it is what it was kept for.
///
/// Both start from **reset account state** (`TestEnv.resetAccountState`) and the
/// note half writes a body unique to the run. Without those two things the
/// container carries the previous run's note and position, and both assertions
/// pass against an app that has stopped persisting anything at all.
///
/// ## Red proof
///
/// The break, re-appliable in one line —
/// `Packages/ReaderFeature/Sources/ReaderFeature/Repository/LiveAnnotationRepository.swift`,
/// in `addNote(bookId:chapterId:anchor:content:)`, delete the single line
/// `try persistCreate(annotation, payload: .notebook(payload), ticket: ticket)`,
/// so the note is returned to the reader and shown in this session but never
/// written to the store:
///
/// | Lane, one run, break applied | Result |
/// |---|---|
/// | pre-existing `ReadQuizUnlockFlowTests` | **6 of 6 passed** (102.5 s) — the old suite cannot see the break at all |
/// | `ExactResumeJourneyTests.testTheReadersOwnNoteSurvivesRelaunch` | **FAILED** (43.3 s) on "A note written before relaunch must survive the app being killed" |
///
/// With the line restored, the same two lanes are green (the journey passes in
/// 43.0 s). Measured on iPhone 17 Pro / iOS 26.5, `-parallel-testing-enabled NO`,
/// clean install, no concurrent build, at commit `ad583d2` — i.e. before the
/// account reset and the run-unique note body were added. Both of those make the
/// journey *harder* to pass (the previous run's note can no longer stand in for
/// this one's), so the proof still holds; it has not been re-measured since.
final class ExactResumeJourneyTests: JourneyTestCase {

    /// A reader action survives the app being killed.
    ///
    /// Nothing here is reachable without doing the step before it — the note
    /// editor opens from a block's own context menu, the annotations list is the
    /// reader's own, and the row asserted after relaunch is one this test wrote
    /// in a previous process.
    func testTheReadersOwnNoteSurvivesRelaunch() {
        robot.waitForShell()
        robot.openBookFromCatalog()

        // The server says this book is started, so Detail offers a resume rather
        // than a start — the affordance the relaunch half of this test re-uses.
        robot.waitUntil("Detail to offer the server's resume action") {
            self.robot.detailPrimaryAction.exists
                && self.robot.detailPrimaryAction.isEnabled
                && self.robot.detailPrimaryAction.label == "Continue Reading"
        }
        robot.startReading()

        // The reader must report a position it has actually measured, not a
        // placeholder: unknown is not the same as zero.
        XCTAssertFalse(
            robot.positionValue.isEmpty,
            "The reader must report a position it has actually measured"
        )

        // A genuine reader action, written on the paragraph the chapter opens on.
        robot.addNote()
        robot.openAnnotationsList()
        XCTAssertTrue(
            robot.noteRow().exists,
            "The note must be readable from the reader's own annotations list"
        )
        robot.closeAnnotationsList()

        // Leave through the reader's own exit, which is what commits the place.
        robot.closeReader()

        relaunchApp()

        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        XCTAssertTrue(
            app.staticTexts[JourneyRobot.chapterTitle].exists,
            "Resume must land on the same chapter, not merely the same book"
        )

        // The claimed unit of user work is still there, in a new process.
        robot.openAnnotationsList()
        XCTAssertTrue(
            robot.noteRow().exists,
            "A note written before relaunch must survive the app being killed"
        )
        robot.closeAnnotationsList()
        robot.closeReader()
    }

    /// The same book, chapter **and read position**.
    ///
    /// The package's highest-value assertion, and the only lane that covers the
    /// *restore* half of the position signal: the saved anchor is written while
    /// the chapter is still loading, before the reading column exists, so it is
    /// honoured by the column's `.task(id:)` seek and would be missed entirely
    /// by an `onChange` observer — which is what WP-READER-SEEK-01 replaced.
    ///
    /// It reaches its mid-chapter position by **jumping to a note from the
    /// highlights list**, not by dragging. Both are real product paths and both
    /// move the reader; the jump was adopted while a sustained drag still wedged
    /// the app (`READER-SCROLL-STALL`, fixed by WP-READER-STALL-01) and is kept
    /// because this journey is about the restore rather than the gesture — the
    /// drag is read end to end by ``ReaderPositionPathsJourneyTests``.
    /// Every assertion below is the one this journey shipped with — where the
    /// reader is taken, that it really moved, that the relaunch comes back to
    /// exactly there, and that it is not where an unread chapter opens. Only the
    /// gesture that gets it mid-chapter changed, so the journey now runs instead
    /// of being skipped, and the drag path stays recorded against the
    /// performance defect that owns it rather than against this one.
    func testTheExactReadPositionSurvivesRelaunch() throws {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        // Where a never-read chapter opens. Captured rather than hard-coded so
        // the comparison does not depend on the fixture's block count — but it
        // is the value the resume assertion must NOT come back to.
        let unreadPosition = robot.positionValue
        XCTAssertFalse(
            unreadPosition.isEmpty,
            "The reader must report a position it has actually measured"
        )

        // Read on to a block the chapter did not open on, through a path a
        // finger can drive: write a note, then jump to it from the reader's own
        // highlights list. `ReaderContentBuilder` puts the noted paragraph at
        // block 1 and the chapter title at block 0, so a jump that works must
        // move the percentage.
        robot.addNote()
        robot.openAnnotationsList()
        XCTAssertTrue(
            robot.noteRow().exists,
            "The note must be readable from the reader's own annotations list"
        )
        robot.jumpToNoteFromAnnotationsList()
        robot.waitUntil(
            "the read percentage to follow the reader to the noted block, "
                + "instead of staying at the chapter-opening \(unreadPosition)",
            timeout: 15
        ) {
            !self.robot.positionValue.isEmpty && self.robot.positionValue != unreadPosition
        }

        let positionBeforeRelaunch = robot.positionValue
        XCTAssertNotEqual(
            positionBeforeRelaunch,
            unreadPosition,
            "The position must have really moved, or the resume check is vacuous"
        )

        robot.closeReader()

        relaunchApp()

        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        // Exact resume: same book, same chapter, same position.
        robot.waitUntil(
            "the reader to resume at exactly \(positionBeforeRelaunch)",
            timeout: 40
        ) {
            self.robot.positionValue == positionBeforeRelaunch
        }
        XCTAssertNotEqual(
            robot.positionValue,
            unreadPosition,
            "Resuming must not land where an unread chapter opens"
        )
        XCTAssertTrue(
            app.staticTexts[JourneyRobot.chapterTitle].exists,
            "Resume must land on the same chapter, not merely the same book"
        )
        robot.closeReader()
    }
}
