import XCTest

/// WP-JOURNEY-01 — the two remaining product paths that move a reader through a
/// chapter, driven with no test seam at all.
///
/// The package's first two passes reported that "all three ways to move this
/// reader's position are broken". That claim was not exhaustive, and an
/// exhaustiveness claim that is not exhaustive is the class of untruth this
/// campaign exists to remove. The reader ships **four** ways forward, not three:
///
/// | Path | Driven by | Result |
/// |---|---|---|
/// | Scrolling the reading column | a real drag | wedges the main thread (`READER-SCROLL-STALL`) |
/// | The chapter scrubber | `adjust` / `onSeek` | dismisses the reader / never republishes the top block (`READER-SEEK-DEAD`) |
/// | Jumping to a note from the highlights list | tapping the row | same dead write — measured here |
/// | Turning pages in paginated mode | a swipe | pages really turn, nothing is banked (`READER-PAGEMODE-POSITION-DEAD`) |
///
/// Both journeys in this file are **product assertions**, not defect
/// assertions: each one requires the reader's measured position to follow the
/// reader, which is what the product promises
/// (`AnnotationsListView`: "Tapping a highlight scrolls the reader to its
/// anchored block"; `ReaderPaginatedView`: "Swipe left or right to advance
/// through pages"). Nothing here is written to pass against today's app, and
/// nothing here asserts the bug — they are kept whole and report as
/// skipped-with-the-defects-named, exactly like the other blocked journeys.
///
/// ## How the two defects were measured
///
/// Set `JourneyTestCase.runsJourneysBlockedByReaderPosition = true` and run
/// this class. Measured on iPhone 17 Pro / iOS 26.5,
/// `-parallel-testing-enabled NO`, clean install, reset account state — **2
/// runs of 2**, each failing at the same assertion with the same value:
///
/// - `testJumpingToANoteFromTheHighlightsListMovesTheReader` fails at "the
///   read percentage to follow the reader to the noted block". The list closes,
///   so the row's jump action ran; the note is anchored to block 1 (the chapter
///   opens on block 0, the title heading), so a working jump must move the
///   reading — and the scrubber holds `4 percent read`, the chapter-opening
///   value, for the whole 15 s bound with the reader still on screen.
/// - `testTurningPagesMovesTheReadersMeasuredPosition` fails at "the read
///   percentage to follow the page the reader is on". Page two's first block is
///   on screen and page one's paragraph is gone, so the reader genuinely moved
///   through the chapter; the scrubber holds `4 percent read` for the whole
///   15 s bound.
///
/// Neither needs a debug seam, which is what makes them product findings: the
/// user can do both of these with a finger, today.
final class ReaderPositionPathsJourneyTests: JourneyTestCase {

    /// The highlights list's own jump: the reader must end up at the block the
    /// note is anchored to.
    ///
    /// Non-vacuous by construction rather than by luck: `ReaderContentBuilder`
    /// emits the chapter title heading as block 0 and the breakdown paragraph —
    /// the paragraph ``JourneyRobot/addNote(_:file:line:)`` writes on — as block
    /// 1. A chapter opens with block 0 on top, so a jump that works *must*
    /// change the percentage the scrubber reports.
    func testJumpingToANoteFromTheHighlightsListMovesTheReader() throws {
        try skipBlockedByReaderPosition(
            "jumping to a noted block from the reader's own highlights list"
        )
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        let openedAt = robot.positionValue
        XCTAssertFalse(
            openedAt.isEmpty,
            "The reader must report a position it has actually measured"
        )

        robot.addNote()
        robot.openAnnotationsList()
        XCTAssertTrue(
            robot.noteRow().exists,
            "The note must be readable from the reader's own annotations list"
        )

        robot.jumpToNoteFromAnnotationsList()

        // Back in the reader, at the note — which is a different block from the
        // one the chapter opened on.
        robot.waitUntil("the reader to be on screen again after the jump") {
            self.robot.positionScrubber.exists
        }
        robot.waitUntil(
            "the read percentage to follow the reader to the noted block, "
                + "instead of staying at the chapter-opening \(openedAt)",
            timeout: 15
        ) {
            !self.robot.positionValue.isEmpty && self.robot.positionValue != openedAt
        }

        robot.closeReader()
    }

    /// Paginated reading mode: turning pages must bank a position, because it is
    /// reading.
    ///
    /// The content assertions come first and are what make this a real
    /// measurement: page two's first block is on screen and page one's paragraph
    /// is not, so the product really did carry the reader forward through the
    /// chapter. Only then is the reading it reports required to follow.
    func testTurningPagesMovesTheReadersMeasuredPosition() throws {
        try skipBlockedByReaderPosition(
            "turning pages in the reader's own paginated reading mode"
        )
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        let openedAt = robot.positionValue
        XCTAssertFalse(
            openedAt.isEmpty,
            "The reader must report a position it has actually measured"
        )

        robot.switchToPaginatedReading()
        robot.waitUntil("the first page to show the chapter opening") {
            self.robot.chapterBlock(JourneyRobot.readerParagraph).exists
        }

        robot.turnPageForward()
        robot.waitUntil("the reader to have carried the reader onto the next page") {
            self.robot.chapterBlock(JourneyRobot.firstTakeaway).exists
                && !self.robot.chapterBlock(JourneyRobot.readerParagraph).exists
        }

        robot.waitUntil(
            "the read percentage to follow the page the reader is on, "
                + "instead of staying at the chapter-opening \(openedAt)",
            timeout: 15
        ) {
            !self.robot.positionValue.isEmpty && self.robot.positionValue != openedAt
        }

        robot.closeReader()
    }
}
