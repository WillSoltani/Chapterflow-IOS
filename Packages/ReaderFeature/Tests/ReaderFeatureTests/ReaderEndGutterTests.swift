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
///
/// ## And with slack, which is the round-3 change
///
/// The number above used to come to rest on `columnTopInset` — the reading line
/// itself — so *reachable* held only through the `<=` in the position rule
/// holding at exact equality, and one point of layout change anywhere below the
/// last block took it away again. ``ReaderEndGutter/readingLineMargin`` moves the
/// resting position half an inset above the line, and the tests below pin that
/// slack in **both** directions: it survives the content below the last block
/// shrinking by just under a margin, and it does not survive shrinking by just
/// over one. Where a bound is judged, it is judged by
/// ``ReaderTopBlockProbe/isAtTopReadingLine(_:)`` — the rule production runs —
/// rather than by this file restating it.
///
/// ## What this file grades, and what it does not
///
/// It grades the **decision about the size**, not the shipped layout. Two of the
/// three inputs are the production rules themselves —
/// ``ReaderEndGutter/height(forColumnHeight:)`` and
/// ``ReaderEndGutter/lastRowHeight(gutterHeight:lastBlockHeight:)``, the second
/// of which is the call `ReaderLastRowLayout` ships the row's height from. The
/// third, ``ReadingColumnLayoutModel``, is a *model* of how
/// `ReaderBlockListView` stacks that row into a scrolling column, and this file
/// renders nothing, so nothing here can see the composition around those rules
/// change.
///
/// What pins the composition is on device:
/// `ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`
/// drags a real chapter to maximum scroll and requires two things of it — that
/// the reader's own measured position reaches the chapter's **last** block
/// (100 percent read, at rest), and that the last block is still wholly inside
/// the reading column when it does. The first is the *reachable* half against
/// the real layout, and it is the one this file cannot have: shrink the list's
/// bottom padding and every test here stays green while the chapter tail stops
/// being measurable on device. This file and that journey are stated together
/// wherever either is claimed, because neither is sufficient alone.
@Suite("Reader end-of-chapter gutter")
struct ReaderEndGutterTests {

    private static let inset = ReaderTopBlockProbe.columnTopInset

    /// iPhone 17 Pro, the geometry every measurement in this package was taken
    /// in: the reading column measured at `(0, 141.3, 402, 732.7)`.
    private static let columnHeight: CGFloat = 732.7

    /// The height the shipped row is given for a last block of `lastBlockHeight`
    /// — the production gutter rule and the production minimum-height rule,
    /// composed exactly as `ReaderLastRowLayout` composes them.
    private static func lastRowHeight(lastBlockHeight: CGFloat) -> CGFloat {
        ReaderEndGutter.lastRowHeight(
            gutterHeight: ReaderEndGutter.height(forColumnHeight: columnHeight),
            lastBlockHeight: lastBlockHeight
        )
    }

    // MARK: - The size itself

    @Test("the gutter is a column less both of the list's content insets, plus the margin")
    func gutterHeightIsAColumnLessBothInsets() {
        #expect(
            ReaderEndGutter.height(forColumnHeight: Self.columnHeight)
                == Self.columnHeight - 2 * Self.inset + ReaderEndGutter.readingLineMargin
        )
    }

    /// The margin is what makes the guarantee a guarantee rather than an
    /// equality that happens to hold, so its own bounds are pinned: strictly
    /// positive (or there is no slack at all) and strictly inside the reading
    /// line (or the last block is carried off the top of the column to buy it).
    @Test("the reading-line margin is real slack, and is spent inside the reading line")
    func theMarginIsStrictlyInsideBothBounds() {
        #expect(ReaderEndGutter.readingLineMargin > 0)
        #expect(ReaderEndGutter.readingLineMargin < Self.inset)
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
            Self.lastRowHeight(lastBlockHeight: tallBlock) == tallBlock,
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
        let top = ReadingColumnLayoutModel.lastBlockTopAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: blocksHeight,
            lastBlockHeight: lastBlockHeight,
            lastRowHeight: Self.lastRowHeight(lastBlockHeight: lastBlockHeight)
        )
        #expect(
            top <= Self.inset,
            "the last block cannot reach the reading line, so the tail of the chapter is unmeasurable"
        )
        // And with slack, not on the bound: `top == inset` satisfies the line
        // above through `<=` holding at exact equality, which is what shipped
        // before ``ReaderEndGutter/readingLineMargin``.
        #expect(
            Self.inset - top >= ReaderEndGutter.readingLineMargin,
            """
            the last block reaches the reading line with no margin, so any change to the \
            padding, the spacing or the safe area below it un-reaches the chapter tail
            """
        )
        // The rule production actually runs, on the frame production actually
        // hands it — not this file's restatement of the bound.
        #expect(
            ReaderTopBlockProbe.isAtTopReadingLine(
                ReadingColumnLayoutModel.lastBlockFrameAtMaxScroll(
                    columnHeight: Self.columnHeight,
                    blocksHeight: blocksHeight,
                    lastBlockHeight: lastBlockHeight,
                    lastRowHeight: Self.lastRowHeight(lastBlockHeight: lastBlockHeight)
                )
            ),
            "the position rule does not report the last block where it comes to rest"
        )
    }

    /// Red without the gutter: this is `READER-CHAPTER-TAIL-UNREACHABLE` itself.
    /// With no gutter at all the last row is just the last block, and the column
    /// stops with that block's *top* far below the reading line.
    @Test("with no gutter the last block never reaches the reading line")
    func withoutTheGutterTheTailIsUnreachable() {
        let lastBlockHeight: CGFloat = 44
        let top = ReadingColumnLayoutModel.lastBlockTopAtMaxScroll(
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
        let top = ReadingColumnLayoutModel.lastBlockTopAtMaxScroll(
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
        let top = ReadingColumnLayoutModel.lastBlockTopAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: 4_200 + lastBlockHeight,
            lastBlockHeight: lastBlockHeight,
            lastRowHeight: Self.lastRowHeight(lastBlockHeight: lastBlockHeight)
        )
        #expect(
            abs(top - (Self.inset - ReaderEndGutter.readingLineMargin)) < 0.5,
            "the last block should come to rest one margin above the reading line, not past it"
        )
        #expect(top + lastBlockHeight <= Self.columnHeight, "and be wholly inside the column when it does")
        // The other wall, with slack of its own: the margin is spent inside the
        // reading line, so the last block's top edge is still below the top of
        // the column by what is left of the inset.
        #expect(
            top >= Self.inset - ReaderEndGutter.readingLineMargin - 0.5,
            "the margin must not be bought by carrying the last block off the top of the column"
        )
        #expect(top >= 0)
    }

    // MARK: - The margin, as slack against the layout changing

    /// What the margin is *for*, stated as the perturbation it survives.
    ///
    /// Every input to the resting position that is not `ReaderEndGutter`'s own
    /// arithmetic enters as content below the last block: the list's bottom
    /// padding, a stack spacing, a safe-area inset. Shrink that by up to
    /// ``ReaderEndGutter/readingLineMargin`` and the last block still comes to
    /// rest on the reading line, judged by the rule production runs.
    ///
    /// It is a *bounded* guarantee and the bound is the point: this is slack,
    /// not immunity. Shrinking by more than the margin un-reaches the tail, and
    /// only the on-device journey can see that happen — which is why
    /// `ReaderPositionPathsJourneyTests` asserts the reader's measured position
    /// reaches the last block, and why this file does not claim to be
    /// sufficient.
    @Test(
        "the last block still reaches the reading line when the content below it shrinks by the margin",
        arguments: [24.0, 44.0, 120.0, 380.0] as [CGFloat]
    )
    func theMarginSurvivesTheContentBelowTheLastBlockShrinking(lastBlockHeight: CGFloat) {
        func reachesTheLine(shrunkBy shrink: CGFloat) -> Bool {
            ReaderTopBlockProbe.isAtTopReadingLine(
                ReadingColumnLayoutModel.lastBlockFrameAtMaxScroll(
                    columnHeight: Self.columnHeight,
                    blocksHeight: 4_200 + lastBlockHeight,
                    lastBlockHeight: lastBlockHeight,
                    lastRowHeight: Self.lastRowHeight(lastBlockHeight: lastBlockHeight),
                    bottomInset: Self.inset - shrink
                )
            )
        }
        let margin = ReaderEndGutter.readingLineMargin
        #expect(
            reachesTheLine(shrunkBy: margin - 0.5),
            """
            the margin is not slack: removing one margin of content from below the last \
            block already un-reaches the chapter tail
            """
        )
        // And the margin is *exactly* what it says, not more: half a point past
        // it the tail is unmeasurable again. Pinned in both directions so the
        // number in the documentation cannot drift away from the number the
        // layout ships.
        #expect(
            reachesTheLine(shrunkBy: margin + 0.5) == false,
            """
            the slack is larger than the declared margin, so the margin is not the bound \
            ReaderEndGutter.readingLineMargin says it is
            """
        )
    }

    /// And the same perturbation against the rule that shipped before the
    /// margin — one point of content removed from below the last block, and the
    /// tail is unmeasurable.
    ///
    /// This is the assertion that makes the margin a decision rather than a
    /// number: without it there is nothing to shrink.
    @Test("the zero-margin gutter loses the reading line to a single point of layout change")
    func theZeroMarginGutterHadNoSlackAtAll() {
        let lastBlockHeight: CGFloat = 44
        let zeroMarginGutter = Self.columnHeight - 2 * Self.inset
        let frame = ReadingColumnLayoutModel.lastBlockFrameAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: 4_200 + lastBlockHeight,
            lastBlockHeight: lastBlockHeight,
            lastRowHeight: ReaderEndGutter.lastRowHeight(
                gutterHeight: zeroMarginGutter,
                lastBlockHeight: lastBlockHeight
            ),
            bottomInset: Self.inset - 1
        )
        #expect(
            ReaderTopBlockProbe.isAtTopReadingLine(frame) == false,
            "if this still reaches the line there was nothing for the margin to add"
        )
    }

    /// The precondition the margin carries, named rather than assumed: the
    /// reading-line rule wants the block to *straddle* the line, so a last block
    /// shorter than the margin comes to rest with its bottom edge above the line
    /// and is unmeasurable for the opposite reason.
    ///
    /// A chapter ends in a text block and the shortest the journey fixture
    /// produces measures **20.3 pt** on iPhone 17 Pro (measured — see
    /// docs/PerfBudget.md), against a margin of 12. Stated here because it is a
    /// real bound on the guarantee, and pinned on device by
    /// `ReaderPositionPathsJourneyTests`, which fails if a shipped chapter ever
    /// ends in a block this short.
    @Test("a last block shorter than the margin is the bound this guarantee has")
    func aLastBlockShorterThanTheMarginIsTheStatedBound() {
        let tooShort = ReaderEndGutter.readingLineMargin / 2
        let frame = ReadingColumnLayoutModel.lastBlockFrameAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: 4_200 + tooShort,
            lastBlockHeight: tooShort,
            lastRowHeight: Self.lastRowHeight(lastBlockHeight: tooShort)
        )
        #expect(
            ReaderTopBlockProbe.isAtTopReadingLine(frame) == false,
            """
            if this reaches the line the stated precondition is not a bound and the \
            documentation on ReaderEndGutter.readingLineMargin is wrong
            """
        )
        // And the height at which it starts holding again is the margin itself.
        let justTall = ReaderEndGutter.readingLineMargin + 1
        #expect(
            ReaderTopBlockProbe.isAtTopReadingLine(
                ReadingColumnLayoutModel.lastBlockFrameAtMaxScroll(
                    columnHeight: Self.columnHeight,
                    blocksHeight: 4_200 + justTall,
                    lastBlockHeight: justTall,
                    lastRowHeight: Self.lastRowHeight(lastBlockHeight: justTall)
                )
            )
        )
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

// MARK: - A model of the reading column, declared as one

/// Arithmetic that reproduces how `ReaderBlockListView` stacks its rows into a
/// scrolling column — **a model of the layout, not the layout**.
///
/// `ReaderBlockListView` pads its content by `columnTopInset` at both ends and
/// stacks the blocks with no spacing between them, and the last row is grown to
/// ``ReaderEndGutter/lastRowHeight(gutterHeight:lastBlockHeight:)``. That is
/// enough to say where the last block comes to rest at maximum scroll without a
/// device, which is what lets the *size decision* be graded in a unit lane at
/// all.
///
/// It lives here, in the test target, rather than on `ReaderEndGutter`, for two
/// reasons. Production never needs it — SwiftUI computes the column's content
/// size and its maximum scroll, not this app — and a model API that nothing in
/// production calls, sitting next to the rules that production does call, reads
/// as part of the shipped layout when it is not (AGENTS §3). Naming it a model,
/// in the target that consumes it, is the honest shape.
///
/// It is not the only thing standing behind the guarantee, and this file does
/// not claim it is:
/// `ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`
/// asserts the same two halves against the composition that actually ships, on
/// device.
enum ReadingColumnLayoutModel {

    /// Where the last block's top edge comes to rest at maximum scroll, measured
    /// from the top of the visible column — the number both halves of the
    /// guarantee are stated in.
    ///
    /// `<= ReaderTopBlockProbe.columnTopInset` is "the last block can reach the
    /// reading line"; `>= 0` is "the last block is still on screen when it
    /// does". The model is the list's own layout: `columnTopInset` of top
    /// padding, every block but the last, the last row, `columnTopInset` of
    /// bottom padding.
    static func lastBlockTopAtMaxScroll(
        columnHeight: CGFloat,
        blocksHeight: CGFloat,
        lastBlockHeight: CGFloat,
        lastRowHeight: CGFloat,
        bottomInset: CGFloat = ReaderTopBlockProbe.columnTopInset
    ) -> CGFloat {
        let inset = ReaderTopBlockProbe.columnTopInset
        let blocksAboveTheLast = blocksHeight - lastBlockHeight
        let contentHeight = inset + blocksAboveTheLast + lastRowHeight + bottomInset
        let maxScroll = max(0, contentHeight - columnHeight)
        return inset + blocksAboveTheLast - maxScroll
    }

    /// The last block's resting frame in the reading column's own coordinate
    /// space — the frame ``ReaderTopBlockProbe/isAtTopReadingLine(_:)`` is
    /// handed in production.
    ///
    /// Zero-width because the reading-line rule is vertical only; the width the
    /// block ships with plays no part in it.
    static func lastBlockFrameAtMaxScroll(
        columnHeight: CGFloat,
        blocksHeight: CGFloat,
        lastBlockHeight: CGFloat,
        lastRowHeight: CGFloat,
        bottomInset: CGFloat = ReaderTopBlockProbe.columnTopInset
    ) -> CGRect {
        CGRect(
            x: 0,
            y: lastBlockTopAtMaxScroll(
                columnHeight: columnHeight,
                blocksHeight: blocksHeight,
                lastBlockHeight: lastBlockHeight,
                lastRowHeight: lastRowHeight,
                bottomInset: bottomInset
            ),
            width: 0,
            height: lastBlockHeight
        )
    }
}
