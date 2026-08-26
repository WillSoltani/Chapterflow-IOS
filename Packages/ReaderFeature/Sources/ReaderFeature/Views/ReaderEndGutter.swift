import SwiftUI
import DesignSystem

/// The empty column below the last block of a chapter, so that **every** block
/// — including the last — can be brought to the reading line.
///
/// Without it the tail of a chapter is unreachable by the position rule: the
/// column stops scrolling once the last block's bottom edge is on screen, and
/// whatever is still below the reading line at that moment can never be
/// measured. Measured on the journey fixture (25 blocks, iPhone 17 Pro):
/// scrolling to the very end left the reader recorded at **45 percent read** and
/// stuck there, because the last screenful is a dense run of short prompts — so
/// the chapter-end CTA, gated on 85 %, could not be reached by reading, and a
/// reader who finished the chapter resumed in the middle of it
/// (`READER-CHAPTER-TAIL-UNREACHABLE`).
///
/// ## The size is a decision, not a bound
///
/// It is close to the *minimum* that makes the last block reachable — that
/// minimum plus ``readingLineMargin`` — and not a whole spare column. Sized as
/// one full column height — which is what the first fix did — maximum scroll
/// puts the last block's bottom edge on the column's *top* edge: the last words
/// of the chapter are off screen above and the reader is left looking at an
/// entirely blank column. The chapter-end CTA does not cover that, because
/// `ChapterEndCTA` is gated on `showQuizCTA && !isLoopComplete` and is gone once
/// the loop is complete. A screen of nothing at the end of every chapter is not
/// a surface DESIGN_LANGUAGE_SPEC G-3 would accept, so the gutter is
/// `columnHeight - 2 × columnTopInset + readingLineMargin`, applied as a minimum
/// height for the last row rather than as padding after it. At maximum scroll
/// that puts the last block's top edge ``readingLineMargin`` **above the reading
/// line** — measurable, fully visible, near the top of the column — for a last
/// block **taller than the margin** and up to the gutter's own height.
///
/// That lower bound is part of the guarantee and not a footnote to it. The
/// position rule asks a block to *straddle* the reading line, so a last block
/// shorter than ``readingLineMargin`` comes to rest wholly above the line and is
/// unmeasurable — the same chapter tail this type exists to make reachable,
/// missed from the other side. It is a narrowing the margin introduced: the
/// zero-margin form rested the block *on* the line and so admitted any positive
/// height. No line of body text renders below 12 pt, so what this bound is
/// really about is a **zero-height** last block — a ``Models/ReaderBlock`` case
/// added without an arm in ``ReaderBlockListView/blockView(for:)``, which falls
/// through to `EmptyView()`. It is checked, not assumed: see
/// ``readingLineMargin``.
///
/// ### The height range each of those holds for
///
/// The gutter is a *minimum*, so a last block taller than it keeps its own
/// height (``lastRowHeight(gutterHeight:lastBlockHeight:)``) and the row stops
/// growing with the gutter. Its resting top edge is then
/// `columnHeight - columnTopInset - lastBlockHeight`, which slides *up* the
/// column as the block gets taller — so two of the three properties above are
/// bounded by that height, and only the third is unconditional:
///
/// - **measurable** — the half the gutter exists for — has no *upper* bound. The
///   block's bottom edge comes to rest at `columnHeight - columnTopInset`, far
///   below the line, and its top edge is never below the line, so
///   ``ReaderTopBlockProbe/isAtTopReadingLine(_:)`` holds for a last block of
///   any height, including one taller than the column. Its one bound is the
///   lower one above, stated on ``readingLineMargin`` and run as heights by
///   `ReaderEndGutterTests.lastBlockReachesTheReadingLine`, which brackets it at
///   6, 12 and 13 pt.
/// - **one margin above the line** holds for
///   `lastBlockHeight <= height(forColumnHeight:)` — 696.7 pt on iPhone 17 Pro.
///   Taller than that the block still reaches the line, but comes to rest higher
///   up: at 708.7 pt its top edge is on the column's own top edge, and at
///   732.7 pt it is 24 pt above it.
/// - **fully visible** holds for `lastBlockHeight <= columnHeight -
///   columnTopInset` — 708.7 pt there. A block taller than the visible column
///   cannot be wholly on screen at any scroll offset, and this layout does not
///   pretend otherwise: it is never *clipped to* the gutter, but at maximum
///   scroll its top edge is above the column while its bottom edge rests one
///   inset above the column's bottom — so what fills the screen is the **end**
///   of the last block, not the blank column the visible half exists to prevent.
///
/// Both bounds are pinned either side, at heights the doc names, by
/// ``ReaderEndGutterTests`` — `lastBlockIsVisibleWhenItReachesTheLine` over the
/// same six heights the reachable half runs, and
/// `theTwoHeightBoundsOnTheRestingPositionAreWhereTheyAreDocumented`.
///
/// The margin is the difference between a guarantee and an arithmetic
/// coincidence, and it is documented on ``readingLineMargin`` rather than here:
/// without it the resting position lands on exactly `columnTopInset`, i.e. on
/// the bound itself.
///
/// ## What the reader is looking at while they are in it
///
/// The gutter shipped as `Color.clear` and disclosed itself as *"not reviewed
/// against DESIGN_LANGUAGE_SPEC"*: a correctness fix that put a full screen of
/// empty page after the last word of every chapter. WP-READER-03 pays that
/// debt. The space now carries ``ReaderChapterEndMark`` — an asterism over a
/// short rule, in the active theme's own tones — which is the typographic
/// convention for the end of a text and the only thing drawn there.
///
/// The mark is **not** drawn by this view. It is a sibling — a third subview of
/// ``ReaderLastRowLayout``, placed at
/// ``markTop(rowHeight:lastBlockHeight:markHeight:)`` — because only the layout
/// knows the last block's measured height, and an overlay centred in this
/// view's own frame lands *inside* a tall last block rather than below it
/// (`READER-ENDMARK-OVER-PROSE`, docs/PerfBudget.md). This view draws nothing at
/// all; it reserves height.
///
/// Either way it changes nothing this type is graded on: the mark is not an
/// input to `ReaderLastRowLayout.sizeThatFits`, so the row's height is still
/// ``lastRowHeight(gutterHeight:lastBlockHeight:)`` over
/// ``height(forColumnHeight:)``, the last block is placed exactly where it was,
/// and it comes to rest exactly as far above the reading line as before.
/// `ReaderEndGutterTests` and `ReaderPositionPathsJourneyTests` are unchanged
/// and both still hold. What is now also held is that the space is not blank:
/// `ReaderCraftSnapshotTests.chapterTailIsDesignedRatherThanBlank` renders the
/// shipped composition against the same composition with the mark left out, and
/// fails when they are the same picture — and
/// `theEndMarkStaysOffTheProseOfATallLastBlock` holds where it is drawn.
///
/// ## What holds each half, and where
///
/// ``ReaderEndGutterTests`` grades the *decision about the size*: the two rules
/// this type owns — ``height(forColumnHeight:)`` and
/// ``lastRowHeight(gutterHeight:lastBlockHeight:)`` — and a model of the list's
/// layout built from them. It renders nothing, so on its own it cannot see the
/// composition around those rules change.
///
/// The **shipped composition** is pinned on device, by
/// `ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`,
/// which runs the layout rather than a model of it:
///
/// - *reachable* is that journey's requirement that the reader's own measured
///   position reaches the chapter's **last** block — 100 percent read, at rest,
///   with the column at its maximum scroll. That is the guarantee this type
///   exists for, stated on the surface that ships it: it is the production
///   probe, in the production coordinate space, reporting the production
///   layout. Shrink the list's bottom padding, the stack's spacing or this
///   margin and it goes red while every unit lane stays green — measured, see
///   docs/PerfBudget.md. The journey's 85 % gate does *not* cover it: with that
///   padding removed the reader came to rest at 90 percent read, past the gate
///   and short of the last block.
/// - *visible* is its assertion that the chapter's last block is still wholly
///   inside the reading column once dragging has run out. Re-written as trailing
///   padding after the last block — the form this replaced — that assertion goes
///   red.
///
/// The four rules are `nonisolated` because they are arithmetic and have two
/// callers off the main actor: ``ReaderLastRowLayout``, whose `Layout`
/// requirements are nonisolated, and this package's tests. Not an escape hatch —
/// no shared mutable state is reached, and nothing is `nonisolated(unsafe)`.
///
/// The height comes from `containerRelativeFrame`, resolved against the enclosing
/// scroll view at layout time. Deliberately not from a `@State` written by the
/// column's own `onGeometryChange`: this list is non-lazy, so a stored property
/// that changes on every frame of a rotation or a dismissal rebuilds every row
/// and re-arms every geometry observer per frame (`READER-CLOSE-WEDGE`).
struct ReaderEndGutter: View {

    var body: some View {
        Color.clear
            // Full width, where this used to be `width: 0`. The row's width is
            // taken from the *block* by
            // ``ReaderLastRowLayout/sizeThatFits(proposal:subviews:cache:)``, so
            // this cannot widen the row. Height is untouched and still resolves
            // through ``height(forColumnHeight:)``.
            //
            // It draws nothing, and the chapter-end mark is deliberately **not**
            // an overlay on it — see ``markTop(rowHeight:lastBlockHeight:markHeight:)``.
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical) { columnHeight, _ in
                ReaderEndGutter.height(forColumnHeight: columnHeight)
            }
            .accessibilityHidden(true)
    }

    // MARK: - Where the chapter-end mark goes

    /// The clear space left below the last line of prose before the mark starts.
    ///
    /// A whole `cfSpacing48`, which is the largest step on the reader's own
    /// scale: this is the gap between the last words of a chapter and the
    /// ornament that says the text has ended, and a printer's mark crowded
    /// against the final line reads as part of the paragraph.
    nonisolated static let markClearance: CGFloat = .cfSpacing48

    /// How much of the row's foot is kept clear of the mark because
    /// `ChapterEndCTA` floats there.
    ///
    /// 180 pt, composed rather than guessed: the panel is a completion hint
    /// (~20) + `cfSpacing12` + a 50 pt primary button + `cfSpacing12` + a 44 pt
    /// secondary row, inside `cfSpacing16` of vertical padding on each side and
    /// `cfSpacing8` of bottom padding — 178 at the default text size, taken to
    /// the next 4 pt step.
    ///
    /// **The bound this has, stated.** At an accessibility text size the panel is
    /// taller than this and the mark can end up behind it. That is cosmetic and
    /// it is the *second* priority here: the mark is decorative and
    /// accessibility-hidden, so a reader who cannot see it loses an ornament,
    /// whereas a mark drawn through the prose costs legibility. The prose
    /// clearance therefore wins whenever the two cannot both be satisfied — see
    /// the `max` in ``markTop(rowHeight:lastBlockHeight:markHeight:)``.
    nonisolated static let chapterEndCTAReserve: CGFloat = 180

    /// Where in the clear band the mark comes to rest, as a fraction of it.
    ///
    /// The golden section rather than the middle. Centring the mark in the band
    /// would move it *up* the page compared with the composition this shipped as
    /// (centred in the gutter, which for a short last block is roughly here);
    /// biasing it down keeps a short chapter's mark where it was drawn and gives
    /// the space the band loses, as the last block grows, to the gap above the
    /// mark rather than to the gap below it.
    nonisolated static let markRestFraction: CGFloat = 0.62

    /// The top edge of ``ReaderChapterEndMark`` inside the last row, in the row's
    /// own coordinates.
    ///
    /// **This is the rule that keeps the mark off the prose**, and it exists
    /// because the composition that did not have it drew the mark *behind the
    /// last paragraph* at large text sizes. The mark used to be an overlay on the
    /// gutter, centred in the gutter's own frame — and `ReaderLastRowLayout`
    /// places the gutter and the block both at the row's top edge, so the mark's
    /// centre landed roughly `height(forColumnHeight:) / 2` below the last
    /// block's *top*. Whenever the last block was taller than about half a column
    /// — a nine-line closing paragraph at an accessibility size clears that on a
    /// ~600 pt column — the asterism and its rule fell inside the block's own
    /// vertical extent, behind prose that carries no opaque background of its
    /// own, so it showed through between the lines.
    ///
    /// The fix is to derive the position from the height the layout **already
    /// measures**: the mark starts ``markClearance`` below the last block's
    /// bottom edge, never above it, for a last block of any height.
    ///
    /// Three inputs, one `max` and one `min`, in priority order:
    ///
    /// - `clearOfProse` — the floor, and the only inviolable one.
    /// - `clearOfTheCTA` — the ceiling, so the mark is not parked under the
    ///   floating chapter-end panel. Given up when it conflicts with the floor.
    /// - the band between them, entered at ``markRestFraction``.
    ///
    /// **What happens when there is no band at all.** Past
    /// `lastBlockHeight >= height(forColumnHeight:)` the row *is* the last block
    /// (``lastRowHeight(gutterHeight:lastBlockHeight:)``) and there is no empty
    /// page below it to mark. The returned position is then past the row's own
    /// bottom edge, the mark is laid out beyond the end of the scroll view's
    /// content, and the reader never sees it. That is the honest answer rather
    /// than a special case: a chapter whose last block fills the column has no
    /// blank tail, which is the only thing this ornament was ever drawn to
    /// occupy.
    nonisolated static func markTop(
        rowHeight: CGFloat,
        lastBlockHeight: CGFloat,
        markHeight: CGFloat
    ) -> CGFloat {
        let clearOfProse = lastBlockHeight + markClearance
        let clearOfTheCTA = rowHeight - chapterEndCTAReserve - markHeight
        let restingInTheBand = clearOfProse + (clearOfTheCTA - clearOfProse) * markRestFraction
        return max(clearOfProse, min(restingInTheBand, clearOfTheCTA))
    }

    /// Whether the row at `index` is the one the gutter is drawn behind.
    ///
    /// Only in the reader's own scrolling column, and only under the last block.
    /// A list that reports no position is a preview, `ReaderContentView`, or a
    /// paginated page — and a paginated page must not grow a screen of blank
    /// space at the end of every page it renders.
    nonisolated static func isLastRowOfTheReadingColumn(
        index: Int,
        blockCount: Int,
        reportsPosition: Bool
    ) -> Bool {
        reportsPosition && blockCount > 0 && index == blockCount - 1
    }

    /// How far **above** the reading line the last block is left to come to
    /// rest — the slack the guarantee is carried with, rather than met exactly.
    ///
    /// Without it the two halves are satisfied on the *edge* of their own
    /// bounds. `columnHeight - 2 x columnTopInset` lands the last block's top
    /// edge on exactly `columnTopInset`, which is the reading line itself, so
    /// ``ReaderTopBlockProbe/isAtTopReadingLine(_:)`` admits it only through the
    /// `<=` in `frame.minY <= columnTopInset` holding at exact equality —
    /// measured on device, at rest, at the revision before this margin (see
    /// docs/PerfBudget.md, `READER-CHAPTER-TAIL-UNREACHABLE`). Any change that
    /// removes so much as a point of content from below the last block — the
    /// list's bottom padding, the stack's spacing, a safe-area inset, the
    /// reading line moving — pushes it past the bound and the tail of every
    /// chapter stops being measurable again.
    ///
    /// **Half the inset, because that is the midpoint of the only interval that
    /// satisfies both halves.** The last block's resting top edge has to be
    /// `<= columnTopInset` to be measurable and `>= 0` to be on screen, so it
    /// has a 24 pt window and the middle of it is the point furthest from both
    /// walls. That buys `readingLineMargin` of slack against content below the
    /// last block shrinking, and `columnTopInset - readingLineMargin` against it
    /// growing.
    ///
    /// **The bound this has, stated — and checked.** A block is at the reading
    /// line when it *straddles* it, so the last block must also be taller than
    /// this margin: below that its bottom edge comes to rest above the line and
    /// it is unmeasurable for the opposite reason. A chapter ends in a text
    /// block; the shortest one the journey fixture produces measures 20.3 pt,
    /// against a margin of 12.
    ///
    /// Two lanes hold it, and neither is the whole of it:
    ///
    /// - `ReaderEndGutterTests.lastBlockReachesTheReadingLine` runs the
    ///   production position rule at 6, 12 and 13 pt — either side of the bound
    ///   and on it — so the bound cannot move without a red. It grades the
    ///   *rule*, and knows nothing about what any chapter actually ships.
    /// - `ReaderPositionPathsJourneyTests` measures the last block of the
    ///   chapter it renders on device and fails if that block does not clear
    ///   this margin. That is the check on **shipped content**, and its bound is
    ///   that it covers one chapter — the journey fixture — and measures the
    ///   XCUI text element, whose height is a lower bound on the padded row the
    ///   probe sees. So it cannot pass while the real block is under the margin,
    ///   and it can fail conservatively; a chapter outside that lane is not
    ///   covered by it at all.
    nonisolated static let readingLineMargin: CGFloat = ReaderTopBlockProbe.columnTopInset / 2

    /// The gutter's own height for a column of `columnHeight`.
    ///
    /// One column height less the list's top *and* bottom content inset — the
    /// list is padded by `columnTopInset` at both ends, and both of those insets
    /// already sit between the last block and the bottom of the content — plus
    /// ``readingLineMargin``, which is what carries the last block past the
    /// reading line instead of onto it.
    nonisolated static func height(forColumnHeight columnHeight: CGFloat) -> CGFloat {
        max(0, columnHeight - 2 * ReaderTopBlockProbe.columnTopInset + readingLineMargin)
    }

    /// The last row's laid-out height: the gutter is a *minimum*, so a last block
    /// taller than a column keeps its own height and is never clipped.
    ///
    /// One definition, two readers. ``ReaderLastRowLayout/sizeThatFits(proposal:subviews:cache:)``
    /// returns exactly this for the row it ships, and `ReaderEndGutterTests`
    /// grades exactly this — so the arithmetic under test cannot drift away from
    /// the height the reader actually gets.
    nonisolated static func lastRowHeight(gutterHeight: CGFloat, lastBlockHeight: CGFloat) -> CGFloat {
        max(lastBlockHeight, gutterHeight)
    }
}

// MARK: - The last row of the reading column

/// Lays the chapter's last block over the end-of-chapter gutter that gives its
/// row a minimum height, and puts the chapter-end mark in the empty page below
/// the block.
///
/// Two subviews or three, in this order: the gutter, then the block, then —
/// optionally — ``ReaderChapterEndMark``. The first two are both placed at the
/// row's top-leading corner, which is what the `ZStack(alignment: .top)` this
/// replaced did. The mark is not: it is placed at
/// ``ReaderEndGutter/markTop(rowHeight:lastBlockHeight:markHeight:)``, derived
/// from the block height measured right here, because the composition that
/// centred it in the gutter drew it **through the last paragraph** at large text
/// sizes.
///
/// The row's **width** is the block's, deliberately and not incidentally: the
/// gutter is full-width and the mark is a decoration, and taking the width from
/// `sizes.last` would let either of them decide how wide a chapter's last row is.
/// Both are indexed by position rather than by `first`/`last` for the same
/// reason — the row's height is the block's and the gutter's, and adding the
/// mark must not be able to change that by arriving at the end of the list.
///
/// A `Layout` rather than that `ZStack` for one reason. The row's height is the
/// number both `READER-CHAPTER-TAIL-UNREACHABLE` and its over-corrected first
/// fix turn on, and a `ZStack` states it only as a *side effect* of stacking —
/// so the rule could only be tested through a hand-written model of the
/// composition, free to stay green while the composition changed underneath it.
/// Stated here, the shipped height is a call to
/// ``ReaderEndGutter/lastRowHeight(gutterHeight:lastBlockHeight:)`` and the
/// shipped mark position is a call to ``ReaderEndGutter/markTop(rowHeight:lastBlockHeight:markHeight:)``.
struct ReaderLastRowLayout: Layout {

    /// The subview positions this layout reads by index. The mark is optional;
    /// nothing else is.
    private enum Slot {
        static let gutter = 0
        static let block = 1
        static let mark = 2
    }

    /// The gutter's height and the block's height, resolved through the same
    /// proposal the row was given, reduced by the shared minimum-height rule.
    ///
    /// The mark is **not** an input. It is a decoration placed inside the row,
    /// and a row that grew to contain it would move the last block's resting
    /// position — the one number `READER-CHAPTER-TAIL-UNREACHABLE` turns on.
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count > Slot.block else { return .zero }
        let gutter = subviews[Slot.gutter].sizeThatFits(proposal)
        let block = subviews[Slot.block].sizeThatFits(proposal)
        return CGSize(
            width: block.width,
            height: ReaderEndGutter.lastRowHeight(
                gutterHeight: gutter.height,
                lastBlockHeight: block.height
            )
        )
    }

    /// The gutter and the block at the row's top-leading corner, each proposed
    /// the row's own width and its natural height — the gutter resolves its
    /// height from the enclosing scroll view regardless, and the block keeps the
    /// height it was measured at. The mark goes below the block, at the position
    /// ``ReaderEndGutter/markTop(rowHeight:lastBlockHeight:markHeight:)`` names.
    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count > Slot.block else { return }
        // One proposal for measuring and for placing, so the height the mark is
        // positioned against is exactly the height the block is placed at.
        let rowProposal = ProposedViewSize(width: bounds.width, height: nil)
        let topLeading = CGPoint(x: bounds.minX, y: bounds.minY)

        subviews[Slot.gutter].place(at: topLeading, anchor: .topLeading, proposal: rowProposal)
        subviews[Slot.block].place(at: topLeading, anchor: .topLeading, proposal: rowProposal)

        guard subviews.count > Slot.mark else { return }
        let mark = subviews[Slot.mark]
        let markSize = mark.sizeThatFits(rowProposal)
        mark.place(
            at: CGPoint(
                x: bounds.minX,
                y: bounds.minY + ReaderEndGutter.markTop(
                    rowHeight: bounds.height,
                    lastBlockHeight: subviews[Slot.block].sizeThatFits(rowProposal).height,
                    markHeight: markSize.height
                )
            ),
            anchor: .topLeading,
            proposal: rowProposal
        )
    }
}
