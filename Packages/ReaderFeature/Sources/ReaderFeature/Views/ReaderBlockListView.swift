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
    /// The gutter is a sibling *inside* the last row's stack rather than trailing
    /// padding on the list, so it grows the row to a column's height without ever
    /// entering the frame the reading-line rule measures: the probe stays on the
    /// block itself. Put the probe outside it and the last block would claim the
    /// reader a whole screen early.
    @ViewBuilder
    private func row(index: Int) -> some View {
        let block = blockRow(index: index, block: blocks[index])
            .padding(.horizontal, .cfSpacing24)
            .id(index)
            .reportsTopBlock(index: index, report: onBlockCrossedTop)

        if ReaderEndGutter.isLastRowOfTheReadingColumn(
            index: index,
            blockCount: blocks.count,
            reportsPosition: onBlockCrossedTop != nil
        ) {
            ZStack(alignment: .top) {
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
/// It is the *minimum* that makes the last block reachable, not a whole spare
/// column. Sized as one full column height — which is what the first fix did —
/// maximum scroll puts the last block's bottom edge on the column's *top* edge:
/// the last words of the chapter are off screen above and the reader is left
/// looking at an entirely blank column. The chapter-end CTA does not cover that,
/// because `ChapterEndCTA` is gated on `showQuizCTA && !isLoopComplete` and is
/// gone once the loop is complete. A screen of nothing at the end of every
/// chapter is not a surface DESIGN_LANGUAGE_SPEC G-3 would accept, so the gutter
/// is exactly `columnHeight - 2 × columnTopInset`, applied as a minimum height
/// for the last row rather than as padding after it. At maximum scroll that puts
/// the last block's top edge **on the reading line** — fully visible, at the top
/// of the column — for a last block of any height, including one taller than the
/// column. ``ReaderEndGutterTests`` pins both halves.
///
/// The height comes from `containerRelativeFrame`, resolved against the enclosing
/// scroll view at layout time. Deliberately not from a `@State` written by the
/// column's own `onGeometryChange`: this list is non-lazy, so a stored property
/// that changes on every frame of a rotation or a dismissal rebuilds every row
/// and re-arms every geometry observer per frame (`READER-CLOSE-WEDGE`).
struct ReaderEndGutter: View {

    var body: some View {
        Color.clear
            .frame(width: 0)
            .containerRelativeFrame(.vertical) { columnHeight, _ in
                ReaderEndGutter.height(forColumnHeight: columnHeight)
            }
            .accessibilityHidden(true)
    }

    /// Whether the row at `index` is the one the gutter is drawn behind.
    ///
    /// Only in the reader's own scrolling column, and only under the last block.
    /// A list that reports no position is a preview, `ReaderContentView`, or a
    /// paginated page — and a paginated page must not grow a screen of blank
    /// space at the end of every page it renders.
    static func isLastRowOfTheReadingColumn(index: Int, blockCount: Int, reportsPosition: Bool) -> Bool {
        reportsPosition && blockCount > 0 && index == blockCount - 1
    }

    /// The gutter's own height for a column of `columnHeight`.
    ///
    /// One column height less the list's top *and* bottom content inset: the
    /// list is padded by `columnTopInset` at both ends, and both of those insets
    /// already sit between the last block and the bottom of the content.
    static func height(forColumnHeight columnHeight: CGFloat) -> CGFloat {
        max(0, columnHeight - 2 * ReaderTopBlockProbe.columnTopInset)
    }

    /// The last row's laid-out height: the gutter is a *minimum*, so a last block
    /// taller than a column keeps its own height and is never clipped.
    static func lastRowHeight(forColumnHeight columnHeight: CGFloat, lastBlockHeight: CGFloat) -> CGFloat {
        max(lastBlockHeight, height(forColumnHeight: columnHeight))
    }

    /// Where the last block's top edge comes to rest at maximum scroll, measured
    /// from the top of the visible column — the number both halves of the
    /// guarantee are stated in.
    ///
    /// `<= ReaderTopBlockProbe.columnTopInset` is "the last block can reach the
    /// reading line"; `>= 0` is "the last block is still on screen when it does".
    /// The model is the list's own layout: `columnTopInset` of top padding, every
    /// block but the last, the last row, `columnTopInset` of bottom padding.
    static func lastBlockTopAtMaxScroll(
        columnHeight: CGFloat,
        blocksHeight: CGFloat,
        lastBlockHeight: CGFloat,
        lastRowHeight: CGFloat
    ) -> CGFloat {
        let inset = ReaderTopBlockProbe.columnTopInset
        let blocksAboveTheLast = blocksHeight - lastBlockHeight
        let contentHeight = inset + blocksAboveTheLast + lastRowHeight + inset
        let maxScroll = max(0, contentHeight - columnHeight)
        return inset + blocksAboveTheLast - maxScroll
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
