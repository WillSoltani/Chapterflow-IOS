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
/// The two halves are separate tests on purpose. The note half runs; the
/// position half still cannot, because it reaches its mid-chapter position by
/// dragging the reading column and that gesture wedges the app
/// (``JourneyTestCase/skipBlockedByScrollStall(_:)``). The reader's position
/// signal itself is fixed — see ``ReaderPositionPathsJourneyTests`` — so what
/// is left is one performance defect, not four dead paths. Splitting keeps the
/// blocked assertion whole and unweakened instead of quietly dropping it from a
/// journey that would otherwise still pass.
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

    /// The half that cannot run: the same book, chapter **and read position**.
    ///
    /// The package's highest-value assertion, kept exactly as it would run. It
    /// reaches its mid-chapter position by dragging, and dragging still wedges
    /// the reader — see ``JourneyTestCase/skipBlockedByScrollStall(_:)``.
    func testTheExactReadPositionSurvivesRelaunch() throws {
        try skipBlockedByScrollStall(
            "dragging the reading column to a mid-chapter position before relaunching"
        )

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

        robot.readForward(swipes: 3)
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
