import SwiftUI
import Models
import DesignSystem

/// The chapter block list — a **non-lazy** vertical stack of rendered
/// `ReaderBlock` items.
///
/// Non-lazy on purpose, and that is the fix for `READER-SCROLL-STALL`. Written
/// as a `LazyVStack`, a sustained upward drag stopped the app's main thread and
/// it did not come back: `sample` put 2,325 of 2,325 main-thread samples in
/// `ScrollViewLayoutComputer.Engine.sizeThatFits` → `LazyStack.measureEstimates`
/// — a lazy stack estimating the height of content it had not laid out, from
/// blocks whose heights are wildly uneven, so the estimate and the scroll view's
/// content size never settled. A chapter is a bounded, known list, so laying it
/// out exactly costs one pass and gives the scroll view a content size that does
/// not move (docs/PerfBudget.md).
///
/// Package-internal. Shared by `ReaderContentView` (which adds a `ScrollView`
/// wrapper) and `ReaderControlSurface` (which wraps it in a `ScrollViewReader`-
/// aware scroll container for anchor-based position restoration).
///
/// Each block is tagged `.id(index)` so callers can use `ScrollViewReader.scrollTo(_:anchor:)`
/// to move the reader across content switches, seeks and restores.
///
/// **Where the reader is, is measured here.** When `onBlockCrossedTop` is
/// supplied, every block watches its own rendered frame in the reading column's
/// coordinate space and reports itself the moment it comes to occupy the
/// column's reading line. That is the only honest source for
/// the position: `.scrollPosition(id:)` does not republish when a programmatic
/// `scrollTo` moves the content, so every seek in the app used to move the
/// reader while the product recorded that they had not moved (`READER-SEEK-DEAD`).
/// A rendered frame cannot lie about that — it follows a gesture, a seek and a
/// restore identically, because it *is* the result of them.
///
/// Nothing here is a stored view property derived from the column's geometry.
/// This list is deliberately non-lazy (above), so a property that
/// changes on every frame of a column move rebuilds all N rows and re-arms all N
/// geometry observers per frame — measured as `READER-CLOSE-WEDGE` in
/// docs/PerfBudget.md. The reading line comes from a named coordinate space and
/// the end gutter from ``ReaderEndGutter``, and neither is a body input.
struct ReaderBlockListView: View {
    let blocks: [ReaderBlock]
    let appearance: ReadingAppearance
    /// When non-nil, every block is wrapped in `AnnotatedBlock` for highlight/note support.
    var annotationModel: AnnotationModel?
    /// Called when the user taps a cross-variant badge to switch depth/tone.
    var switchToVariantTone: ((String, String) -> Void)?
    /// Called with a block's index when that block comes to occupy the top
    /// reading line of the scrolling column it is rendered in.
    ///
    /// `nil` for lists that are not the reader's own scrolling column (previews,
    /// `ReaderContentView`, a paginated page), which have no position to report
    /// and no column to measure against.
    var onBlockCrossedTop: ((Int) -> Void)?
    /// The block a citation jump has landed the reader on, which wears the
    /// highlight wash until it fades. `nil` for no wash — which is every list
    /// that is not the reader's own column, and the column itself most of the
    /// time.
    var washedBlockIndex: Int?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { index in
                row(index: index)
            }
        }
        .padding(.vertical, ReaderTopBlockProbe.columnTopInset)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
    }

    /// One measured block row, and — for the last one, in the reader's own
    /// scrolling column — the end-of-chapter gutter it needs to be reachable.
    ///
    /// The gutter is a sibling *inside* the last row rather than trailing
    /// padding on the list, so it grows the row to a column's height without ever
    /// entering the frame the reading-line rule measures: the probe stays on the
    /// block itself. Put the probe outside it and the last block would claim the
    /// reader a whole screen early.
    ///
    /// Composed by ``ReaderLastRowLayout`` rather than by a `ZStack`, so the
    /// height this row actually ships with is a *call to* the rule
    /// ``ReaderEndGutterTests`` grades rather than a side effect of stacking
    /// that a second, hand-written copy of the rule stands in for.
    @ViewBuilder
    private func row(index: Int) -> some View {
        let block = blockRow(index: index, block: blocks[index])
            .padding(.horizontal, .cfSpacing24)
            .citationWash(isOn: washedBlockIndex == index, reduceMotion: reduceMotion)
            .id(index)
            .reportsTopBlock(index: index, report: onBlockCrossedTop)

        if ReaderEndGutter.isLastRowOfTheReadingColumn(
            index: index,
            blockCount: blocks.count,
            reportsPosition: onBlockCrossedTop != nil
        ) {
            ReaderLastRowLayout {
                ReaderEndGutter()
                block
            }
        } else {
            block
        }
    }

    // MARK: - Block row (with or without annotation wrapper)

    @ViewBuilder
    private func blockRow(index: Int, block: ReaderBlock) -> some View {
        if let annotationModel, !block.plainText.isEmpty {
            AnnotatedBlock(
                blockIndex: index,
                blockText: block.plainText,
                blockType: block.typeName,
                annotationModel: annotationModel,
                currentVariantLabel: annotationModel.currentVariantKey,
                currentToneLabel: annotationModel.currentToneKey,
                onSwitchVariantTone: switchToVariantTone
            ) {
                blockView(for: block)
            }
        } else {
            blockView(for: block)
        }
    }

    // MARK: - Block dispatch

    @ViewBuilder
    private func blockView(for block: ReaderBlock) -> some View {
        switch block {
        case .heading(let text, let isChapterTitle):
            HeadingBlockView(text: text, isChapterTitle: isChapterTitle)
        case .paragraph(let text):
            ParagraphBlockView(text: text)
        case .bullet(let text):
            BulletBlockView(text: text)
        case .keyTakeaway(let kt):
            KeyTakeawayBlockView(takeaway: kt)
        case .example(let ex):
            ExampleBlockView(example: ex)
        case .implementationPlanItem(let item):
            ImplementationPlanItemView(item: item)
        case .recap(let recap):
            RecapBlockView(recap: recap)
        case .pullQuote(let line):
            PullQuoteBlockView(line: line)
        case .callout(let title, let body):
            CalloutBlockView(title: title, bodyText: body)
        default:
            v21BlockView(for: block)
        }
    }

    /// Dispatches v21 premium-chrome and experience-plan blocks.
    ///
    /// Called via `default:` from `blockView(for:)` to keep that function's
    /// cyclomatic complexity within the project limit. New v21 cases must be
    /// added here exhaustively.
    @ViewBuilder
    private func v21BlockView(for block: ReaderBlock) -> some View {
        switch block {
        case .hookBanner(let text):
            HookBannerView(text: text)
        case .counterintuitionCallout(let text):
            CounterIntuitionView(text: text)
        case .tryThisNowDirective(let text):
            TryThisNowView(text: text)
        case .v21KeyTakeawayCard(let text):
            V21KeyTakeawayView(text: text)
        case .failureRecoveryBlock(let recovery):
            FailureRecoveryView(recovery: recovery)
        case .transferPromptBlock(let transfer):
            TransferPromptView(transfer: transfer)
        case .behaviorLoopBlock(let loop, let examples, let ifThenPlans):
            BehaviorLoopView(loop: loop, examples: examples, ifThenPlans: ifThenPlans)
        default:
            EmptyView()
        }
    }
}

// MARK: - The citation highlight wash

private extension View {
    /// The accent-tinted wash that tells a reader arriving from a citation
    /// *where they landed* (DESIGN_LANGUAGE_SPEC §Reader).
    ///
    /// Drawn **behind** the prose rather than over it: a tint on top of body
    /// text lowers its contrast for the two seconds a reader is most likely to
    /// be reading it, which would be an accessibility regression bought with a
    /// flourish. Behind it, the block reads as a highlighted passage in a book.
    ///
    /// Under Reduce Motion the wash cross-fades instead of scaling in
    /// (``ReaderMotion/washTransition(reduceMotion:)``), and both curves come
    /// from ``ReaderMotion`` so the branch is assertable without rendering.
    @ViewBuilder
    func citationWash(isOn: Bool, reduceMotion: Bool) -> some View {
        self.background {
            if isOn {
                CitationWashBackground()
                    .transition(ReaderMotion.washTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(ReaderMotion.wash(reduceMotion: reduceMotion), value: isOn)
    }
}

/// The wash itself: the theme's own accent at reading strength, on the card
/// radius the rest of the reader's surfaces use.
private struct CitationWashBackground: View {

    @Environment(\.readerAppearance) private var appearance

    /// Strong enough to find at a glance, light enough that body text over it
    /// keeps its contrast. Every theme's accent is tuned for 4.5:1 against its
    /// page, so a low-alpha wash of that accent stays comfortably readable.
    private static let tintOpacity: Double = 0.14

    var body: some View {
        RoundedRectangle(cornerRadius: CFCornerRadius.card, style: .continuous)
            .fill(appearance.colors.accent.opacity(Self.tintOpacity))
            .padding(.horizontal, .cfSpacing8)
            .padding(.vertical, -.cfSpacing4)
            .accessibilityHidden(true)
    }
}

// MARK: - End-of-chapter gutter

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
/// It is an **overlay inside this view's existing frame**, so it changes
/// nothing this type is graded on: the row's height is still
/// ``lastRowHeight(gutterHeight:lastBlockHeight:)`` over
/// ``height(forColumnHeight:)``, the last block is placed exactly where it was,
/// and it comes to rest exactly as far above the reading line as before.
/// `ReaderEndGutterTests` and `ReaderPositionPathsJourneyTests` are unchanged
/// and both still hold. What is now also held is that the space is not blank:
/// `ReaderCraftSnapshotTests.chapterTailIsDesignedRatherThanBlank` renders the
/// shipped composition against the same composition with a drawing-nothing
/// gutter of identical height, and fails when they are the same picture.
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
/// The three rules are `nonisolated` because they are arithmetic and have two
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
            // this cannot widen the row; it only gives the mark a measure to be
            // centred in. Height is untouched and still resolves through
            // ``height(forColumnHeight:)``.
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical) { columnHeight, _ in
                ReaderEndGutter.height(forColumnHeight: columnHeight)
            }
            // Centred rather than at the foot of the gutter: at maximum scroll
            // the foot of the gutter is where `ChapterEndCTA` floats, and a mark
            // underneath a panel is a mark nobody sees.
            .overlay { ReaderChapterEndMark() }
            .accessibilityHidden(true)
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
/// row a minimum height.
///
/// Exactly two subviews, in this order: the gutter, then the block. Both are
/// placed at the row's top-leading corner, which is what the
/// `ZStack(alignment: .top)` this replaced did.
///
/// The row's **width** is the block's, deliberately and not incidentally: the
/// gutter is full-width since WP-READER-03 gave it a mark to centre, and taking
/// the width from `sizes.last` would let a decorative overlay decide how wide a
/// chapter's last row is.
///
/// A `Layout` rather than that `ZStack` for one reason. The row's height is the
/// number both `READER-CHAPTER-TAIL-UNREACHABLE` and its over-corrected first
/// fix turn on, and a `ZStack` states it only as a *side effect* of stacking —
/// so the rule could only be tested through a hand-written model of the
/// composition, free to stay green while the composition changed underneath it.
/// Stated here, the shipped height is a call to
/// ``ReaderEndGutter/lastRowHeight(gutterHeight:lastBlockHeight:)``.
struct ReaderLastRowLayout: Layout {

    /// The gutter's height and the block's height, resolved through the same
    /// proposal the row was given, reduced by the shared minimum-height rule.
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(proposal) }
        guard let gutter = sizes.first, let block = sizes.last else { return .zero }
        return CGSize(
            width: block.width,
            height: ReaderEndGutter.lastRowHeight(
                gutterHeight: gutter.height,
                lastBlockHeight: block.height
            )
        )
    }

    /// Both subviews at the row's top-leading corner, each proposed the row's
    /// own width and its natural height — the gutter resolves its height from
    /// the enclosing scroll view regardless, and the block keeps the height it
    /// was measured at.
    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        for subview in subviews {
            subview.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: nil)
            )
        }
    }
}

// MARK: - ReaderBlock plain-text extraction

extension ReaderBlock {
    /// The plain text content of the block, used as the annotation anchor snippet.
    ///
    /// Returns `""` for purely structural blocks (behavior loops, etc.) where
    /// annotation doesn't make semantic sense; `AnnotatedBlock` skips those.
    var plainText: String {
        switch self {
        case .heading(let text, _):              return text
        case .paragraph(let text):              return text
        case .bullet(let text):                  return text
        case .hookBanner(let text):              return text
        case .counterintuitionCallout(let text): return text
        case .tryThisNowDirective(let text):     return text
        case .v21KeyTakeawayCard(let text):      return text
        case .pullQuote(let line):               return line.text
        case .callout(_, let body):              return body
        case .keyTakeaway(let kt):               return kt.point
        case .example(let ex):                   return ex.scenario
        case .implementationPlanItem(let item):  return item.plan
        case .recap(let recap):                  return recap.text ?? recap.retrieve ?? ""
        case .failureRecoveryBlock:              return ""
        case .transferPromptBlock:               return ""
        case .behaviorLoopBlock:                 return ""
        }
    }

    /// A short type identifier stored in the annotation anchor.
    var typeName: String {
        switch self {
        case .heading:                   return "heading"
        case .paragraph:                 return "paragraph"
        case .bullet:                    return "bullet"
        case .keyTakeaway:               return "keyTakeaway"
        case .example:                   return "example"
        case .implementationPlanItem:    return "implementationPlan"
        case .recap:                     return "recap"
        case .pullQuote:                 return "pullQuote"
        case .callout:                   return "callout"
        case .hookBanner:                return "hookBanner"
        case .counterintuitionCallout:   return "counterintuition"
        case .tryThisNowDirective:       return "tryThisNow"
        case .v21KeyTakeawayCard:        return "v21KeyTakeaway"
        case .failureRecoveryBlock:      return "failureRecovery"
        case .transferPromptBlock:       return "transferPrompt"
        case .behaviorLoopBlock:         return "behaviorLoop"
        }
    }
}
