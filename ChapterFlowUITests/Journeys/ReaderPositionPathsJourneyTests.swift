import XCTest

/// WP-JOURNEY-01 — the two remaining product paths that move a reader through a
/// chapter, driven with no test seam at all.
///
/// The package's first two passes reported that "all three ways to move this
/// reader's position are broken". That claim was not exhaustive, and an
/// exhaustiveness claim that is not exhaustive is the class of untruth this
/// campaign exists to remove. The reader ships **four** ways forward, not three:
///
/// | Path | Driven by | Result when this file was written |
/// |---|---|---|
/// | Scrolling the reading column | a real drag | wedged the main thread (`READER-SCROLL-STALL`, fixed by WP-READER-STALL-01 — asserted below) |
/// | The chapter scrubber | `adjust` / `onSeek` | dismisses the reader / never republishes the top block (`READER-SEEK-DEAD`) |
/// | Jumping to a note from the highlights list | tapping the row | the reader IS carried; nothing is banked — measured here |
/// | Turning pages in paginated mode | a swipe | pages really turn, nothing is banked (`READER-PAGEMODE-POSITION-DEAD`) |
///
/// Both journeys in this file are **product assertions**, not defect
/// assertions: each one requires the reader's measured position to follow the
/// reader, which is what the product promises
/// (`AnnotationsListView`: "Tapping a highlight scrolls the reader to its
/// anchored block"; `ReaderPaginatedView`: "Swipe left or right to advance
/// through pages"). Nothing here was written to pass against the app of the
/// day, and nothing here asserts the bug.
///
/// **They now run unconditionally.** WP-READER-SEEK-01 replaced the dead
/// `.scrollPosition(id:)` signal with a measurement of where the chapter's
/// blocks actually came to rest, and gave paginated reading a page-to-block map
/// to report through, so both of these are the proof rather than the skip. The
/// assertions below are the ones this file shipped with, unweakened; only the
/// skips are gone.
///
/// ## How the two defects were measured, before they were fixed
///
/// Measured on iPhone 17 Pro / iOS 26.5, `-parallel-testing-enabled NO`, clean
/// install, reset account state — **2 runs of 2**, each failing at the same
/// assertion with the same value:
///
/// - `testJumpingToANoteFromTheHighlightsListMovesTheReader` passes its content
///   assertion and fails at "the read percentage to follow the reader to the
///   noted block". The jump itself works: with the reading column's own frame
///   unchanged at `(0, 141.3, 402, 732.7)`, every chapter block moves up by the
///   same 139.7 pt as the list dismisses — the noted paragraph from 147.7 pt
///   below the column's top to 8.0 pt below it, and the chapter-opening title
///   heading up out of the column entirely (its bottom edge 133.3, above the
///   column top). It stays there for the rest of the journey. So the reader is
///   taken to the note; what is dead is the banking. The scrubber holds
///   `4 percent read`, the chapter-opening value, for the whole 15 s bound.
///   Two candidate mechanisms fit "the percentage did not move" — the seek
///   being swallowed, or the scroll running while `.scrollPosition(id:)` fails
///   to republish — and the frame measurement is what tells them apart. It is
///   the second.
/// - `testTurningPagesMovesTheReadersMeasuredPosition` fails at "the read
///   percentage to follow the page the reader is on". Page two's first block is
///   on screen and page one's paragraph is gone, so the reader genuinely moved
///   through the chapter; the scrubber holds `4 percent read` for the whole
///   15 s bound.
///
/// Neither needs a debug seam, which is what makes them product findings: the
/// user can do both of these with a finger, today.
final class ReaderPositionPathsJourneyTests: JourneyTestCase {

    /// Reading the chapter the way a reader reads it — by dragging the column —
    /// carries the reader to the end of it.
    ///
    /// This is the path `READER-SCROLL-STALL` made undriveable, and the lane
    /// that keeps it driveable (WP-READER-STALL-01, docs/PerfBudget.md). Two
    /// things it asserts, both of which the defect denied:
    ///
    /// 1. the drag is survivable at all — a sustained drag used to leave the
    ///    app's main thread inside SwiftUI layout and it did not come back, so
    ///    this journey used to end in `process main thread busy for 30.0s`
    ///    rather than in an assertion;
    /// 2. the reading the product reports reaches the **end** of the chapter.
    ///    The column stops scrolling once the last block's bottom edge is on
    ///    screen, so without an end-of-chapter gutter everything still below the
    ///    reading line at that moment is unreachable: measured on this fixture,
    ///    the reader ran out of chapter at **45 percent read** and stayed there.
    /// 3. the end of the chapter is still **on screen** when the reader gets
    ///    there. That is the other half of the end-of-chapter gutter's
    ///    guarantee, and the half its first size got wrong in the opposite
    ///    direction: a gutter of one whole column, or the same size applied as
    ///    trailing padding after the last block, carries the last words of the
    ///    chapter off the *top* of the column at maximum scroll and leaves the
    ///    reader looking at an entirely blank screen. `ChapterEndCTA` does not
    ///    cover it — it is gated on `showQuizCTA && !isLoopComplete` and is gone
    ///    once the loop is complete.
    ///
    /// 4. the reader's own measured position reaches the chapter's **last**
    ///    block — 100 percent read, at rest. That is the end-of-chapter
    ///    guarantee stated as the product statement it is, and the 85 percent
    ///    gate above does not imply it — measured: with the block list's bottom
    ///    padding removed this journey came to rest at 90 percent read, past
    ///    the gate and short of the last block, with every other assertion here
    ///    still green.
    ///
    /// 5. the chapter it renders **satisfies the precondition** the guarantee
    ///    carries. The gutter rests the last block one `readingLineMargin`
    ///    (12 pt) above the reading line and the position rule wants a block to
    ///    straddle that line, so a last block shorter than the margin comes to
    ///    rest wholly above it and is never reported — the same unreachable
    ///    chapter tail, missed from the other side. Nothing else could see that:
    ///    `ReaderEndGutterTests` grades the rule and knows nothing about what a
    ///    chapter ships, and assertion 4 would fail while naming the wrong
    ///    cause. Bounded twice, and both bounds are stated at the assertion: it
    ///    covers the one chapter this lane renders, and the height it reads is
    ///    the XCUI text element's, a lower bound on the padded row the probe
    ///    measures.
    ///
    /// Only this journey is on the third, fourth and fifth assertions.
    /// `ReaderEndGutterTests` grades the *size decision* against a model of the
    /// list's layout; it renders nothing, so a change to the composition — the
    /// exact change that shipped the blank column the first time — leaves it
    /// green. This runs the composition. Measured, on this revision: shrinking
    /// the block list's bottom padding to nothing leaves every unit lane green,
    /// leaves assertions 1-3 green, and fails assertion 4 (docs/PerfBudget.md,
    /// `READER-CHAPTER-TAIL-UNREACHABLE`).
    ///
    /// `readForward(until:)` stops on the product's own signal — the percentage
    /// no longer moving — and is bounded by the block count the reader itself
    /// reports, so a reader that stops advancing fails this in seconds instead
    /// of scrolling forever.
    func testReadingTheChapterByDraggingCarriesTheReaderToItsEnd() throws {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        let openedAt = robot.positionValue
        XCTAssertFalse(
            openedAt.isEmpty,
            "The reader must report a position it has actually measured"
        )
        XCTAssertLessThan(
            robot.positionPercent,
            85,
            "A chapter that opens at the end would make this journey vacuous"
        )
        // Taken here, while the percentage can still be inverted into a block
        // count: a chapter opens with block 0 on the reading line, so the first
        // percentage the scrubber reports is `1 / blockCount`. Near the end of
        // the chapter that inversion is meaningless, so the bound for the last
        // stretch of dragging has to be captured at the start.
        let dragCeiling = (robot.measuredBlockCount() ?? 40) * JourneyRobot.dragsPerBlockCeiling

        robot.readForward(until: "the reader to reach the end of the chapter") {
            self.robot.positionPercent >= 85
        }

        XCTAssertGreaterThanOrEqual(
            robot.positionPercent,
            85,
            "Dragging to the end of the column must carry the reader's measured "
                + "position to the end of the chapter"
        )
        XCTAssertTrue(
            app.buttons["Take the quiz for this chapter"].exists,
            "Reading to the end must offer the chapter-end CTA it gates on 85 percent"
        )

        // Reachable is asserted. Now visible — read where the guarantee is
        // stated, at the column's maximum scroll, which is where the last block
        // comes to rest and stays.
        let dragsToTheEnd = robot.dragToTheEndOfTheColumn(ceiling: dragCeiling)
        XCTAssertGreaterThan(
            robot.readingColumnHeight,
            0,
            "The reading column must still be on screen at the end of the chapter"
        )
        robot.waitUntil(
            "the chapter's last block — \"\(JourneyRobot.lastChapterBlock)\" — to be "
                + "wholly inside the reading column once dragging has run out "
                + "(\(dragsToTheEnd) further drags). An end-of-chapter gutter "
                + "that over-provisions scrolls the end of the chapter off the "
                + "top and ends every chapter on a blank screen",
            timeout: 8
        ) {
            guard let end = self.robot.placement(of: JourneyRobot.lastChapterBlock) else {
                return false
            }
            let columnHeight = self.robot.readingColumnHeight
            return columnHeight > 0
                && end.offsetBelowColumnTop >= 0
                && end.offsetBelowColumnTop + end.height <= columnHeight
        }

        // The precondition the guarantee carries, checked against the chapter
        // that actually ships rather than assumed of it.
        //
        // The gutter rests the last block one `readingLineMargin` ABOVE the
        // reading line, and the position rule wants a block to straddle that
        // line — so a last block shorter than the margin comes to rest wholly
        // above it and is never reported. The reader would then scroll to the
        // very end of the chapter and stop short of 100 percent, with the
        // column at maximum scroll and nothing anywhere going red: the unit
        // lane grades the rule and cannot know what a chapter ships, and the
        // assertion below would fail while naming the wrong cause.
        //
        // No line of body text renders below 12 pt, so what this catches is a
        // ZERO-height last block — a `ReaderBlock` case added to the model
        // without an arm in `ReaderBlockListView.blockView(for:)`, which falls
        // through to `EmptyView()` and renders nothing at all.
        //
        // Two bounds on this check, both real. It covers the ONE chapter this
        // lane renders, not the catalog. And XCUI measures the text element
        // while the reading-line rule measures the padded row around it, so
        // this height is a LOWER bound on the height the probe sees: it cannot
        // pass while the real block is under the margin, and it can fail
        // conservatively if the text alone is.
        let lastBlock = try XCTUnwrap(
            robot.placement(of: JourneyRobot.lastChapterBlock),
            "The chapter's last block must be placed inside the reading column to be measured"
        )
        XCTAssertGreaterThan(
            lastBlock.height,
            JourneyRobot.readingLineMarginPoints,
            "This chapter's last block measures \(lastBlock.height) pt, which does not clear the "
                + "\(JourneyRobot.readingLineMarginPoints) pt reading-line margin the "
                + "end-of-chapter gutter rests it above. A last block that short comes to rest "
                + "wholly ABOVE the reading line, is never reported, and makes the chapter's "
                + "tail unreachable however far the reader scrolls — READER-CHAPTER-TAIL-"
                + "UNREACHABLE from the opposite side. A zero height here means the last block "
                + "rendered nothing: check ReaderBlockListView.blockView(for:) covers its type"
        )

        // And the guarantee itself, on the surface that ships it: the reader's
        // own measured position has to reach the chapter's LAST block. The
        // 85 percent gate above does not cover this — with the block list's
        // bottom padding removed the reader came to rest at 90 percent read,
        // past that gate — and neither does any unit lane, because the resting
        // position is produced by the composition (the list's padding, the
        // stack's spacing, the safe area and the gutter together) rather than
        // by the gutter's arithmetic alone. Remove a point of content from
        // below the last block and this is the only assertion in the
        // repository that goes red.
        //
        // `restedAt` is captured before the wait, which is after the column has
        // already been measured at rest by the assertion above — so a failure
        // says what the reader was actually reporting rather than only that it
        // was not 100.
        let restedAt = robot.positionValue
        robot.waitUntil(
            "the reader's own measured position to reach the chapter's LAST block — "
                + "100 percent read — once dragging has run out. The column came to "
                + "rest reporting \(restedAt.isEmpty ? "nothing" : restedAt). Anything "
                + "short of the last block is a chapter whose tail cannot be brought to "
                + "the reading line, which is READER-CHAPTER-TAIL-UNREACHABLE again",
            timeout: 8
        ) {
            self.robot.positionPercent == 100
        }
        // Read once more, unbounded. The percentage is sticky — it moves only
        // when some block reports itself at the reading line — so a 100 seen
        // while the column was still bouncing back from its over-scroll would
        // survive the wait above and then be overwritten by the block that
        // actually claims the line at rest. This read is what catches that: it
        // asks for the resting value, after the settle, and cannot be satisfied
        // by a frame in the middle of one.
        XCTAssertEqual(
            robot.positionPercent,
            100,
            "The reader must still be at the end of the chapter once the column has "
                + "settled, not only while it was bouncing back from the over-scroll"
        )

        robot.closeReader()
    }

    /// The highlights list's own jump: the reader must end up at the block the
    /// note is anchored to, and the reading it reports must follow.
    ///
    /// Non-vacuous by construction rather than by luck: `ReaderContentBuilder`
    /// emits the chapter title heading as block 0 and the breakdown paragraph —
    /// the paragraph ``JourneyRobot/addNote(_:file:line:)`` writes on — as block
    /// 1. A chapter opens with block 0 on top, so a jump that works *must*
    /// change the percentage the scrubber reports.
    ///
    /// The content assertion comes first, exactly as the paging journey's does,
    /// and it is the half that passes: the reader really is carried to the note
    /// (measured — see the class docs). Keeping it in front of the percentage
    /// assertion is what stops this journey being read as "the jump does
    /// nothing"; what is dead is only what the reader's position is worth
    /// afterwards.
    func testJumpingToANoteFromTheHighlightsListMovesTheReader() throws {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        let openedAt = robot.positionValue
        XCTAssertFalse(
            openedAt.isEmpty,
            "The reader must report a position it has actually measured"
        )

        robot.addNote()

        // Where the noted paragraph sits before anything jumps. The chapter
        // opened on the block above it, so it is some way down the column — the
        // baseline the jump has to beat.
        let notedBlockAtChapterOpening = try XCTUnwrap(
            robot.placement(of: JourneyRobot.readerParagraph),
            "The noted paragraph must be placed inside the reader's reading column"
        )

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

        // The content assertion: the product really does carry the reader to the
        // note. Measured against the reading column's own frame, so chrome that
        // hides as the list dismisses cannot be mistaken for a scroll, and
        // against the block's own height, so the bound scales with the content
        // rather than being a constant that happens to pass.
        robot.waitUntil(
            "the reader to come to rest at the noted block — the note's paragraph "
                + "at the top of the reading column, not "
                + "\(Int(notedBlockAtChapterOpening.offsetBelowColumnTop)) pt down it "
                + "where the chapter opened",
            timeout: 15
        ) {
            guard let now = self.robot.placement(of: JourneyRobot.readerParagraph) else {
                return false
            }
            return now.offsetBelowColumnTop < now.height
                && now.offsetBelowColumnTop < notedBlockAtChapterOpening.offsetBelowColumnTop
        }

        // And the reading the product reports must follow the reader it moved.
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
        // The reader's own page indicator reports the page it has *measured* on
        // screen, so its presence is the product saying it knows where the
        // reader is — the half a pager that renders perfectly and measures
        // nothing cannot fake.
        robot.waitUntil("the reader to report the page it has measured on screen") {
            self.robot.pageIndicator(reporting: 1).exists
        }

        robot.turnPageForward()
        robot.waitUntil("the reader to have carried the reader onto the next page") {
            self.robot.chapterBlock(JourneyRobot.firstTakeaway).exists
                && !self.robot.chapterBlock(JourneyRobot.readerParagraph).exists
        }
        robot.waitUntil("the reader to report the second page as the one on screen") {
            self.robot.pageIndicator(reporting: 2).exists
        }

        robot.waitUntil(
            "the read percentage to follow the page the reader is on, "
                + "instead of staying at the chapter-opening \(openedAt)",
            timeout: 15
        ) {
            !self.robot.positionValue.isEmpty && self.robot.positionValue != openedAt
        }

        // And back. Reading backwards is reading, so the position has to follow
        // the reader the other way too — but this is also what makes the
        // assertion above non-vacuous. The reader's position in paginated mode
        // is measured from the page in front of them; a measurement that named
        // *every* laid-out page, rather than the one on screen, would move the
        // percentage off the opening value exactly as a correct one does. It
        // cannot bring it back.
        robot.turnPageBackward()
        robot.waitUntil("the reader to be carried back onto the first page") {
            self.robot.chapterBlock(JourneyRobot.readerParagraph).exists
                && !self.robot.chapterBlock(JourneyRobot.firstTakeaway).exists
        }
        robot.waitUntil("the reader to report the first page as the one on screen again") {
            self.robot.pageIndicator(reporting: 1).exists
        }
        robot.waitUntil(
            "the read percentage to follow the reader back to the first page, "
                + "back to the chapter-opening \(openedAt)",
            timeout: 15
        ) {
            self.robot.positionValue == openedAt
        }

        robot.closeReader()
    }
}
