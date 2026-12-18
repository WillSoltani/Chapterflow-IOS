import Foundation
import SwiftUI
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
///   reading line, for a last block of any height **taller than the margin**.
///   That lower bound is the one bound this half has, and it is a narrowing the
///   margin introduced: the zero-margin form admitted a block of any positive
///   height. It is run as heights rather than only written down —
///   ``lastBlockReachesTheReadingLine(lastBlockHeight:)`` brackets it (6 below,
///   12 on, 13 above), ``aLastBlockShorterThanTheMarginIsTheStatedBound()``
///   states it as the bound, and `ReaderPositionPathsJourneyTests` fails on
///   device if the chapter it renders ends in a block that does not clear it;
/// - **visible** — it must still be on screen when it gets there, *for a last
///   block up to the height of the visible column*. That height bound is real
///   and it is only on this half: a block taller than the column cannot be
///   wholly on screen at any offset, and one taller than the gutter comes to
///   rest above the margin rather than on it. Sized as one whole column (the
///   first fix), maximum scroll left the last words of the chapter off screen
///   *above* the column and the reader looking at nothing — which is the failure
///   this half exists to catch, at every height it can be caught at.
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

    /// The margin's **exact value**, pinned — because a second lane carries it as
    /// a literal and cannot import this package to ask.
    ///
    /// `ReaderPositionPathsJourneyTests` runs in the UI-test target, in another
    /// process, against the installed app; it cannot see
    /// ``ReaderEndGutter/readingLineMargin``. Its check that a shipped chapter's
    /// last block clears the margin therefore carries the number as
    /// `JourneyRobot.readingLineMarginPoints`. Two copies of a number is a drift
    /// hazard, so this expectation is the interlock: change the margin and this
    /// goes red, naming the other copy, instead of the journey quietly checking
    /// against a number the layout no longer uses.
    ///
    /// The bounds either side of it are the previous expectation's job; this one
    /// is only about the two copies agreeing.
    @Test("the margin is the number the on-device lane carries as a literal")
    func theMarginIsTheNumberTheJourneyChecksAgainst() {
        #expect(
            ReaderEndGutter.readingLineMargin == 12,
            """
            readingLineMargin has changed. JourneyRobot.readingLineMarginPoints in \
            ChapterFlowUITests/Journeys/JourneyRobot.swift carries this number as a literal \
            — update it, or the on-device check that a shipped chapter's last block clears \
            the margin is checking against the wrong margin
            """
        )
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
    /// recap card, and a block taller than the whole column — **and across the
    /// one height at which it stops holding.**
    ///
    /// This half has no *upper* bound: the resting top edge is `inset - margin`
    /// for every block up to the gutter's own height and slides further up past
    /// it, so `frame.minY <= columnTopInset` holds throughout. Its bound is a
    /// **lower** one, and it comes from the other half of the position rule:
    /// `frame.maxY > columnTopInset`, which asks the block to *straddle* the
    /// line rather than merely to have travelled far enough. The block comes to
    /// rest one margin above the line, so it straddles it exactly when it is
    /// **taller than the margin** — 12 pt here.
    ///
    /// Round 4: this parameterization used to start at 24, which is two margins
    /// up from where the guarantee stops holding, so the narrowing the margin
    /// introduced — the zero-margin form admitted a block of any positive height
    /// — was carried in prose and by
    /// ``aLastBlockShorterThanTheMarginIsTheStatedBound()`` alone and never as a
    /// height this lane ran. A chapter whose last block was shorter than the
    /// margin would have failed to reach its tail with nothing here going red.
    /// The arguments now bracket the bound — 6 below it, 12 **on** it, 13 above
    /// it — and every height is judged by the production rule.
    ///
    /// The first two expectations are unconditional and hold at every height,
    /// short ones included: the last block does travel far enough. What a
    /// sub-margin block loses is only the straddle, and that is stated as the
    /// failure it is rather than left out of the arguments.
    @Test(
        "the last block reaches the reading line at every height above the margin, and stops there",
        arguments: [6.0, 12.0, 13.0, 24.0, 44.0, 120.0, 380.0, 732.7, 1_100.0] as [CGFloat]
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
        let reachesTheLine = ReaderTopBlockProbe.isAtTopReadingLine(
            ReadingColumnLayoutModel.lastBlockFrameAtMaxScroll(
                columnHeight: Self.columnHeight,
                blocksHeight: blocksHeight,
                lastBlockHeight: lastBlockHeight,
                lastRowHeight: Self.lastRowHeight(lastBlockHeight: lastBlockHeight)
            )
        )
        if lastBlockHeight > ReaderEndGutter.readingLineMargin {
            #expect(
                reachesTheLine,
                "the position rule does not report the last block where it comes to rest"
            )
        } else {
            #expect(
                reachesTheLine == false,
                """
                a last block at or below the margin reports itself at the reading line, so the \
                lower bound ReaderEndGutter.readingLineMargin documents is not the bound the \
                layout has — and the documentation, the journey's height check and \
                docs/PerfBudget.md are all stating a narrowing that is not there
                """
            )
            // And *why* it fails, so the two ways a block can miss the line are
            // never confused: it is not that the column stopped short — the two
            // expectations above hold here too — it is that the block comes to
            // rest wholly above the line rather than straddling it.
            #expect(
                top + lastBlockHeight <= Self.inset,
                "a sub-margin last block must miss the line by resting above it, not below it"
            )
        }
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

    /// And what this package ships instead: the last block lands one margin above
    /// the reading line, fully on screen — **for the height range each of those
    /// two holds for**, which is not "any height" and is not the same range.
    ///
    /// The gutter is a *minimum*, so past its own height the last block is the
    /// row and its resting top edge is `columnHeight - inset - lastBlockHeight`,
    /// sliding up the column as the block grows. In this geometry (column 732.7,
    /// inset 24, margin 12, gutter 696.7):
    ///
    /// - **one margin above the line** — `top == inset - margin` — holds for
    ///   `lastBlockHeight <= 696.7`. At 732.7 the block rests at `top == -24`.
    /// - **wholly on screen** — `top >= 0` — holds for
    ///   `lastBlockHeight <= columnHeight - inset` = 708.7. Nothing can make a
    ///   block taller than the visible column wholly visible at any offset, and
    ///   the heights past that are asserted for what the layout *does* guarantee
    ///   there instead: the block keeps its own height rather than being clipped
    ///   to the gutter, and its bottom edge still rests one inset above the
    ///   column's bottom edge — so what is on screen at maximum scroll is the
    ///   **end** of the last block, not a blank column.
    ///
    /// *Reachable* has neither of those upper bounds — its only bound is a lower
    /// one, on ``aLastBlockShorterThanTheMarginIsTheStatedBound()`` — and
    /// ``lastBlockReachesTheReadingLine(lastBlockHeight:)`` runs the production
    /// rule over these same six heights and holds at all of them.
    ///
    /// This parameterization used to stop at 380, which dropped exactly the two
    /// heights at which `ReaderEndGutter`'s documented "for a last block of any
    /// height" broke — so the only lane that could have failed on that claim was
    /// the one lane that never saw it. Both bounds now have a case either side,
    /// here and in
    /// ``theTwoHeightBoundsOnTheRestingPositionAreWhereTheyAreDocumented()``.
    @Test(
        "the last block is still on screen when it reaches the reading line",
        arguments: [24.0, 44.0, 120.0, 380.0, 732.7, 1_100.0] as [CGFloat]
    )
    func lastBlockIsVisibleWhenItReachesTheLine(lastBlockHeight: CGFloat) {
        let margin = ReaderEndGutter.readingLineMargin
        let gutter = ReaderEndGutter.height(forColumnHeight: Self.columnHeight)
        let top = ReadingColumnLayoutModel.lastBlockTopAtMaxScroll(
            columnHeight: Self.columnHeight,
            blocksHeight: 4_200 + lastBlockHeight,
            lastBlockHeight: lastBlockHeight,
            lastRowHeight: Self.lastRowHeight(lastBlockHeight: lastBlockHeight)
        )
        if lastBlockHeight <= gutter {
            #expect(
                abs(top - (Self.inset - margin)) < 0.5,
                "the last block should come to rest one margin above the reading line, not past it"
            )
            // The other wall, with slack of its own: the margin is spent inside
            // the reading line, so the last block's top edge is still below the
            // top of the column by what is left of the inset.
            #expect(
                top >= Self.inset - margin - 0.5,
                "the margin must not be bought by carrying the last block off the top of the column"
            )
        } else {
            #expect(
                abs(top - (Self.columnHeight - Self.inset - lastBlockHeight)) < 0.5,
                """
                a last block taller than the gutter is the row's height, so it must come to \
                rest its own height above the column's bottom inset and no lower
                """
            )
            #expect(
                top < Self.inset - margin,
                "and it rests above the margin, which is the upper bound that half has"
            )
        }
        // Wholly on screen, at every height that can be — and stated as false,
        // rather than dropped, at the heights that cannot.
        if lastBlockHeight <= Self.columnHeight - Self.inset {
            #expect(top >= 0, "the last block is carried off the top of the column")
        } else {
            #expect(top < 0, "a block taller than the visible column cannot be wholly on screen")
        }
        // True at every height, tall ones included: the block is never clipped
        // to the gutter, and its bottom edge rests inside the column — so the
        // end of the chapter is what the reader is left looking at.
        #expect(top + lastBlockHeight <= Self.columnHeight, "and be wholly inside the column when it does")
        #expect(Self.lastRowHeight(lastBlockHeight: lastBlockHeight) >= lastBlockHeight)
    }

    /// The two height bounds above, pinned as bounds: a case either side of each,
    /// so neither number in the documentation can drift away from the layout.
    ///
    /// Half a point either side, because points are the unit and the arithmetic
    /// is exact at the bound itself.
    @Test("each half stops holding at exactly the height the documentation names")
    func theTwoHeightBoundsOnTheRestingPositionAreWhereTheyAreDocumented() {
        let margin = ReaderEndGutter.readingLineMargin
        let gutter = ReaderEndGutter.height(forColumnHeight: Self.columnHeight)
        func top(_ lastBlockHeight: CGFloat) -> CGFloat {
            ReadingColumnLayoutModel.lastBlockTopAtMaxScroll(
                columnHeight: Self.columnHeight,
                blocksHeight: 4_200 + lastBlockHeight,
                lastBlockHeight: lastBlockHeight,
                lastRowHeight: Self.lastRowHeight(lastBlockHeight: lastBlockHeight)
            )
        }
        // Bound one: the margin holds up to the gutter's own height, and the
        // first point past it costs exactly that point.
        #expect(abs(top(gutter) - (Self.inset - margin)) < 0.5)
        #expect(abs(top(gutter + 1) - (Self.inset - margin - 1)) < 0.5)
        // Bound two: on screen up to the visible column, and not past it. At the
        // bound the resting top edge is the column's own top edge, exactly.
        let visibleColumn = Self.columnHeight - Self.inset
        #expect(abs(top(visibleColumn)) < 0.5)
        #expect(top(visibleColumn + 1) <= -0.5)
        // And reachable past both, which is the half with no upper bound at all.
        for height in [gutter + 1, visibleColumn + 1, Self.columnHeight * 2] {
            #expect(
                ReaderTopBlockProbe.isAtTopReadingLine(
                    ReadingColumnLayoutModel.lastBlockFrameAtMaxScroll(
                        columnHeight: Self.columnHeight,
                        blocksHeight: 4_200 + height,
                        lastBlockHeight: height,
                        lastRowHeight: Self.lastRowHeight(lastBlockHeight: height)
                    )
                ),
                "the reachable half must have no height bound; that is what the gutter exists for"
            )
        }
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
    /// docs/PerfBudget.md), against a margin of 12. No line of body text renders
    /// below the margin, so the realistic violator is not short text at all: it
    /// is a **zero-height** last block — a `ReaderBlock` case added to the model
    /// without a matching arm in `ReaderBlockListView.blockView(for:)`, which
    /// falls through to `EmptyView()` and renders nothing. Ending a chapter on
    /// one would make its tail unreachable and nothing in this package would
    /// notice.
    ///
    /// That is why the bound is not only stated here. On device,
    /// `ReaderPositionPathsJourneyTests` measures the last block it renders and
    /// fails if it does not clear the margin — bounded, and the bound is stated
    /// there: it covers the chapters that lane renders, which is one.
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

    /// A paginated page and a preview build `ReaderBlockListView` with no position
    /// report, and must not grow a screen of blank space at the end of every page.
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

// MARK: - The chapter-end Ask copy (V3-12)

/// Render-guard pattern (`ReaderRenderGuardTests`): the panel renders off-screen
/// and its Ask copy is read from the view tree it builds. The reader's Ask carries
/// the chapter (INT-W3 `0669f5c`, `ReadingFlowWiring.presentAsk`); the panel keeps
/// its book-level copy, and this pin makes any change to it deliberate.
extension ReaderEndGutterTests {
    @MainActor
    @Test("the chapter-end Ask ships \"Ask the book\", spoken as \"Ask a question about this book\"")
    func chapterEndAskCopyIsPinned() {
        func panel(_ onAsk: (() -> Void)?) -> ChapterEndCTA {
            ChapterEndCTA(chapterTitle: "Atomic Habits", onTakeQuiz: {}, onListen: {}, onAsk: onAsk, onReflect: {})
        }
        func strings(_ value: Any, _ depth: Int = 0) -> [String] {
            if let text = value as? String { return [text] }
            return depth < 64 ? Mirror(reflecting: value).children.flatMap { strings($0.value, depth + 1) } : []
        }
        for (scheme, type) in [(ColorScheme.light, DynamicTypeSize.large), (.dark, .accessibility5)] {
            let renderer = ImageRenderer(content: panel({}).environment(\.colorScheme, scheme)
                .environment(\.dynamicTypeSize, type).frame(width: 320, height: 568))
#if canImport(AppKit)
            #expect(renderer.nsImage != nil, "\(scheme) \(type)")
#else
            #expect(renderer.uiImage != nil, "\(scheme) \(type)")
#endif
        }
        let withAsk = strings(panel({}).body), withoutAsk = strings(panel(nil).body)
        #expect(withoutAsk.contains("Listen") && withoutAsk.contains("Reflect"), "walk misses the actions: \(withoutAsk)")
        #expect(withAsk.contains("Ask the book") && withAsk.contains("Ask a question about this book"), "\(withAsk)")
        #expect(!withoutAsk.contains("Ask the book"), "no Ask copy without an Ask action")
    }
}
