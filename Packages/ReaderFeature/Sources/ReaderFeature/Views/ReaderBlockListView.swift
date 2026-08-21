import SwiftUI
import Models
import DesignSystem

/// The chapter block list — a lazy vertical stack of rendered `ReaderBlock` items.
///
/// Package-internal. Shared by `ReaderContentView` (which adds a `ScrollView`
/// wrapper) and `ReaderControlSurface` (which wraps it in a `ScrollViewReader`-
/// aware scroll container for anchor-based position restoration).
///
/// Each block is tagged `.id(index)` so callers can use `ScrollViewReader.scrollTo(_:anchor:)`
/// to move the reader across content switches, seeks and restores.
///
/// **Where the reader is, is measured here.** When `onBlockCrossedTop` is
/// supplied, every block watches its own rendered frame in the window and
/// reports itself the moment it comes to occupy the reading line of
/// ``columnFrame``. That is the only honest source for
/// the position: `.scrollPosition(id:)` does not republish when a programmatic
/// `scrollTo` moves the content, so every seek in the app used to move the
/// reader while the product recorded that they had not moved (`READER-SEEK-DEAD`).
/// A rendered frame cannot lie about that — it follows a gesture, a seek and a
/// restore identically, because it *is* the result of them.
struct ReaderBlockListView: View {
    let blocks: [ReaderBlock]
    let appearance: ReadingAppearance
    /// When non-nil, every block is wrapped in `AnnotatedBlock` for highlight/note support.
    var annotationModel: AnnotationModel?
    /// Called when the user taps a cross-variant badge to switch depth/tone.
    var switchToVariantTone: ((String, String) -> Void)?
    /// The reading column's own frame in the window, measured where the column
    /// is built (``ReaderScrollColumn``) and handed down so each block can tell
    /// whether it is the one on the reading line.
    ///
    /// `.zero` for lists that are not the reader's own scrolling column, which
    /// report nothing — and is also what stops a block reporting before the
    /// column has been laid out at all.
    var columnFrame: CGRect = .zero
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
                blockRow(index: index, block: blocks[index])
                    .padding(.horizontal, .cfSpacing24)
                    .id(index)
                    .reportsTopBlock(index: index, inColumn: columnFrame, report: onBlockCrossedTop)
            }
        }
        .padding(.vertical, ReaderTopBlockProbe.columnTopInset)
        .padding(.bottom, endGutter)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
    }

    /// Empty column below the last block, so that **every** block — including
    /// the last — can be brought to the reading line.
    ///
    /// Without it the tail of a chapter is unreachable by the position rule: the
    /// column stops scrolling once the last block's bottom edge is on screen,
    /// and whatever is still below the reading line at that moment can never be
    /// measured. Measured on the journey fixture (25 blocks, iPhone 17 Pro):
    /// scrolling to the very end left the reader recorded at **45 percent read**
    /// and stuck there, because the last screenful is a dense run of short
    /// prompts — so the chapter-end CTA, gated on 85 %, could not be reached by
    /// reading, and a reader who finished the chapter resumed in the middle of
    /// it.
    ///
    /// One column-height less the inset is exactly the space that guarantees it
    /// for a block of any height, and it is the end-of-chapter gutter a paged
    /// reader has anyway — the chapter-end CTA is drawn over it.
    ///
    /// Zero for lists that are not the reader's own scrolling column: a
    /// paginated page must not grow a screen of blank space, and a preview has
    /// no column to measure.
    private var endGutter: CGFloat {
        guard onBlockCrossedTop != nil else { return 0 }
        return max(0, columnFrame.height - ReaderTopBlockProbe.columnTopInset)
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
