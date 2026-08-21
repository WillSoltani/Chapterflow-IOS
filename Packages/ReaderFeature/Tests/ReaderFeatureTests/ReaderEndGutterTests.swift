import Foundation
import Testing
@testable import ReaderFeature

// MARK: - The end of a chapter

/// WP-READER-STALL-01 — `READER-CHAPTER-TAIL-UNREACHABLE`, and what the fix for
/// it is allowed to do to the surface.
///
/// A scrolling column stops once the last block's bottom edge is on screen, so
/// everything still below the reading line at that moment can never be measured:
/// on the journey fixture the reader ran out of chapter at 45 percent read and
/// stayed there. The fix is an end-of-chapter gutter, and its *size* is the
/// decision this file pins, in both directions:
///
/// - **reachable** — the last block's top edge must be able to come to the
///   reading line, for a last block of any height;
/// - **visible** — it must still be on screen when it gets there. Sized as one
///   whole column (the first fix), maximum scroll left the last words of the
///   chapter off screen *above* the column and the reader looking at nothing.
///
/// Both are stated in one number: where the last block's top edge comes to rest
/// at maximum scroll, measured down from the top of the visible column.
@Suite("Reader end-of-chapter gutter")
struct ReaderEndGutterTests {

    private static let inset = ReaderTopBlockProbe.columnTopInset

    /// iPhone 17 Pro, the geometry every measurement in this package was taken
    /// in: the reading column measured at `(0, 141.3, 402, 732.7)`.
    private static let columnHeight: CGFloat = 732.7

    // MARK: - The size itself

    @Test("the gutter is a column less both of the list's content insets")
    func gutterHeightIsAColumnLessBothInsets() {
        #expect(ReaderEndGutter.height(forColumnHeight: Self.columnHeight) == Self.columnHeight - 2 * Self.inset)
    }

    @Test("a column shorter than its own insets gets no gutter rather than a negative one")
    func gutterNeverGoesNegative() {
        #expect(ReaderEndGutter.height(forColumnHeight: 0) == 0)
        #expect(ReaderEndGutter.height(forColumnHeight: Self.inset) == 0)
    }

    @Test("the gutter is a minimum height, so a last block taller than a column keeps its own")
    func gutterIsAMinimumNotAnOverride() {
        let tallBlock = Self.columnHeight + 400
        #expect(
            ReaderEndGutter.lastRowHeight(forColumnHeight: Self.columnHeight, lastBlockHeight: tallBlock) == tallBlock,
            "a last block taller than the column must not be clipped to the gutter"
        )
    }

    // MARK: - Reachable

    /// The guarantee the gutter exists for, across the range of last-block
    /// heights a chapter actually ends in — a one-line prompt, a paragraph, a
    /// recap card, and a block taller than the whole column.
    @Test(
        "the last block can be brought to the reading line, whatever its height",
        arguments: [24.0, 44.0, 120.0, 380.0, 732.7, 1_100.0] as [CGFloat]
    )
    func lastBlockReachesTheReadingLine(lastBlockHeight: CGFloat) {
        let blocksHeight = 4_200 + lastBlockHeight
        let top = ReaderEndGutter.lastBlockTopAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: blocksHeight,
            lastBlockHeight: lastBlockHeight,
            lastRowHeight: ReaderEndGutter.lastRowHeight(
                forColumnHeight: Self.columnHeight,
                lastBlockHeight: lastBlockHeight
            )
        )
        #expect(
            top <= Self.inset,
            "the last block cannot reach the reading line, so the tail of the chapter is unmeasurable"
        )
    }

    /// Red without the gutter: this is `READER-CHAPTER-TAIL-UNREACHABLE` itself.
    /// With no gutter at all the last row is just the last block, and the column
    /// stops with that block's *top* far below the reading line.
    @Test("with no gutter the last block never reaches the reading line")
    func withoutTheGutterTheTailIsUnreachable() {
        let lastBlockHeight: CGFloat = 44
        let top = ReaderEndGutter.lastBlockTopAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: 4_244,
            lastBlockHeight: lastBlockHeight,
            lastRowHeight: lastBlockHeight
        )
        #expect(top > Self.inset, "if this is <= the inset there is nothing for the gutter to fix")
    }

    // MARK: - Visible

    /// The half the first fix got wrong. A gutter of one whole column height,
    /// applied as trailing padding *after* the last block, over-provisions by the
    /// last block's height plus an inset — so at maximum scroll the last block's
    /// bottom edge sits on the column's top edge and the reader sees an entirely
    /// blank column. `ChapterEndCTA` does not cover it: it is gated on
    /// `showQuizCTA && !isLoopComplete` and is gone once the loop is complete.
    @Test("a full-column trailing gutter scrolls the end of the chapter off the top")
    func aFullColumnTrailingGutterHidesTheLastBlock() {
        let lastBlockHeight: CGFloat = 44
        let oldGutter = Self.columnHeight - Self.inset
        let top = ReaderEndGutter.lastBlockTopAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: 4_244,
            lastBlockHeight: lastBlockHeight,
            lastRowHeight: lastBlockHeight + oldGutter
        )
        // Half a point of tolerance: the arithmetic is exactly 0 and the units
        // are points, so this is float noise and nothing else.
        #expect(top + lastBlockHeight <= 0.5, "the last block is entirely above the visible column")
    }

    /// And what this package ships instead: the last block lands exactly on the
    /// reading line, fully on screen.
    @Test(
        "the last block is still on screen when it reaches the reading line",
        arguments: [24.0, 44.0, 120.0, 380.0] as [CGFloat]
    )
    func lastBlockIsVisibleWhenItReachesTheLine(lastBlockHeight: CGFloat) {
        let top = ReaderEndGutter.lastBlockTopAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: 4_200 + lastBlockHeight,
            lastBlockHeight: lastBlockHeight,
            lastRowHeight: ReaderEndGutter.lastRowHeight(
                forColumnHeight: Self.columnHeight,
                lastBlockHeight: lastBlockHeight
            )
        )
        #expect(
            abs(top - Self.inset) < 0.5,
            "the last block should come to rest on the reading line, not past it"
        )
        #expect(top + lastBlockHeight <= Self.columnHeight, "and be wholly inside the column when it does")
    }

    // MARK: - Only the reading column

    @Test("only the last row of the reader's own scrolling column carries the gutter")
    func gutterBelongsOnlyToTheLastRowOfTheReadingColumn() {
        #expect(ReaderEndGutter.isLastRowOfTheReadingColumn(index: 24, blockCount: 25, reportsPosition: true))
        #expect(ReaderEndGutter.isLastRowOfTheReadingColumn(index: 23, blockCount: 25, reportsPosition: true) == false)
    }

    /// A paginated page, a preview and `ReaderContentView` report no position and
    /// must not grow a screen of blank space at the end of every page.
    @Test("a list that reports no position gets no gutter on any row")
    func listsThatReportNoPositionGetNoGutter() {
        for index in 0..<4 {
            #expect(
                ReaderEndGutter.isLastRowOfTheReadingColumn(
                    index: index,
                    blockCount: 4,
                    reportsPosition: false
                ) == false
            )
        }
    }

    @Test("an empty chapter has no last row to put a gutter under")
    func emptyChapterHasNoGutterRow() {
        #expect(ReaderEndGutter.isLastRowOfTheReadingColumn(index: 0, blockCount: 0, reportsPosition: true) == false)
    }
}
