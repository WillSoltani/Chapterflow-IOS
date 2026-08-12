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
/// the *same* book, the *same* chapter and the *same* read position, with the
/// note the user wrote still there.
///
/// Red proof, measured on base `35a383d` + this diff in one full
/// `-only-testing:ChapterFlowUITests` run: 33 tests passed and the only two
/// failures were this journey and the central-loop one. Every pre-existing test
/// is green against an app that does NOT bring the reader back to the position
/// it was left at. This test fails on exactly that, at the resume comparison
/// below — the assertion the old suite had no way to make, because it never
/// opened a book.
final class ExactResumeJourneyTests: CFUITestCase {

    private var robot: JourneyRobot { JourneyRobot(app: app) }

    func testPositionAndNoteSurviveRelaunchAndResumeExactly() {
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

        // Where a never-read chapter opens. Captured rather than hard-coded so
        // the comparison does not depend on the fixture's block count — but it
        // is the value the resume assertion must NOT come back to.
        let unreadPosition = robot.positionValue
        XCTAssertFalse(
            unreadPosition.isEmpty,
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

        // Then read forward to a real mid-chapter position.
        robot.readForward(swipes: 3)
        let positionBeforeRelaunch = robot.positionValue
        XCTAssertNotEqual(
            positionBeforeRelaunch,
            unreadPosition,
            "The position must have really moved, or the resume check is vacuous"
        )

        // Leave through the reader's own exit, which is what commits the place.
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

        // The claimed unit of user work is still there.
        robot.openAnnotationsList()
        XCTAssertTrue(
            robot.noteRow().exists,
            "A note written before relaunch must survive the app being killed"
        )
        robot.closeAnnotationsList()
        robot.closeReader()
    }

    // MARK: - Relaunch

    /// Terminates and relaunches the app with the identical launch environment.
    ///
    /// Deliberately not a fresh install: the whole point is that the on-disk,
    /// account-scoped state written by the previous run is still there.
    private func relaunchApp() {
        app.terminate()
        robot.waitUntil("the app to terminate", timeout: 30) {
            self.app.state == .notRunning
        }
        app.launch()
        robot.waitUntil("the app to be running again", timeout: 60) {
            self.app.state == .runningForeground
        }
    }
}
