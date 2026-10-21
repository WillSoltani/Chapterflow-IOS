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
/// Package-internal, and the one block renderer the package has (CL-159). The
/// reader builds it twice: the continuous column (``ReaderScrollColumn``, a
/// `ScrollViewReader`-aware container for anchor-based position restoration)
/// and one list per page in paginated reading (``ReaderPageContent``). The
/// previews render it too, so a preview shows what a reader is shown.
///
/// Each block is tagged `.id(index)` with its **chapter** index
/// (``startIndex`` + row) so callers can use `ScrollViewReader.scrollTo(_:anchor:)`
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
    /// a paginated page), which have no position to report and no column to
    /// measure against.
    var onBlockCrossedTop: ((Int) -> Void)?
    /// Where a row's citation wash comes from — a fixed answer for the lists
    /// that can never have one, or the live reader model.
    ///
    /// Deliberately a *source* rather than the washed index itself. Reading the
    /// armed wash is a read of an observable property, and this list is
    /// non-lazy: read here, in the body that builds every row, arming or fading
    /// a wash re-creates all N rows and re-arms all N geometry probes
    /// (`READER-CLOSE-WEDGE`). The source is carried down untouched and resolved
    /// inside ``CitationWashLayer``, a leaf behind one block, so what a wash
    /// invalidates is the leaves and not the rows. See
    /// ``ReaderCitationWashSource``.
    var wash: ReaderCitationWashSource = .fixed(nil)
    /// The chapter index of ``blocks``' first element: `0` for the whole
    /// chapter, and `pagination.blockIndices(onPage:).lowerBound` for a page.
    ///
    /// Every index this list hands to annotation, anchor, wash and position
    /// code is `startIndex + row` (CL-013). A page that numbered its rows from
    /// zero would file a highlight made on page 2 against a block on page 1, and
    /// switching modes would show it on the wrong paragraph or not at all.
    var startIndex = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { index in
                row(index: index)
            }
        }
        .padding(.vertical, ReaderTopBlockProbe.columnTopInset)
        // The design system's prose measure (CL-130): about 70 characters of
        // `.body`, scaling with Dynamic Type, centred in a wider window.
        .readableWidth()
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
    /// ``ReaderChapterEndMark`` is a third sibling rather than an overlay on the
    /// gutter, because the layout is the only place the last block's measured
    /// height exists — and the mark has to be placed *below* that height or it
    /// draws through the last paragraph.
    ///
    /// Composed by ``ReaderLastRowLayout`` rather than by a `ZStack`, so the
    /// height this row actually ships with is a *call to* the rule
    /// ``ReaderEndGutterTests`` grades rather than a side effect of stacking
    /// that a second, hand-written copy of the rule stands in for.
    ///
    /// Internal rather than private so a test can read the row the list really
    /// builds — which block index it annotates and washes — without a renderer.
    @ViewBuilder
    func row(index: Int) -> some View {
        let chapterIndex = startIndex + index
        let block = blockRow(index: chapterIndex, block: blocks[index])
            .padding(.horizontal, .cfSpacing24)
            // `.background { }` does not evaluate its content while this body
            // runs, so the wash is read one level down and not here.
            .background { CitationWashLayer(source: wash, index: chapterIndex) }
            .id(chapterIndex)
            .reportsTopBlock(index: chapterIndex, report: onBlockCrossedTop)

        if ReaderEndGutter.isLastRowOfTheReadingColumn(
            index: index,
            blockCount: blocks.count,
            reportsPosition: onBlockCrossedTop != nil
        ) {
            ReaderLastRowLayout {
                ReaderEndGutter()
                block
                ReaderChapterEndMark()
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

/// Where a block list's citation wash is read from.
///
/// Two cases, because there are two kinds of block list and only one of them can
/// ever be washed:
///
/// - ``fixed(_:)`` — a value decided by the caller. Every list that is not one
///   of the reader's own (previews, the render lanes) and, as `.fixed(nil)`,
///   the default.
/// - ``live(_:)`` — the reader's own lists, the scrolling column and every
///   paginated page, which read ``ReaderControlsModel/citationWash``.
///
/// **The reason this is a source and not a `Bool`.** `citationWash` is
/// observable, and whatever body reads it is rebuilt when it changes. The
/// reading column's block list is deliberately non-lazy, so a read in
/// ``ReaderBlockListView/body`` or in ``ReaderScrollColumnContent/body`` rebuilds
/// every row and re-arms every geometry probe (`READER-CLOSE-WEDGE`, and see
/// `READER-WASH-WEDGE` in docs/PerfBudget.md for the same cost arriving through
/// this exact door). Carried as a value and resolved inside
/// ``CitationWashLayer``, the read happens in a leaf behind one block instead.
///
/// **What that does and does not buy, exactly.** Every row's layer observes the
/// same property, so arming or fading a wash still invalidates all N of them —
/// what it no longer invalidates is the rows themselves, so nothing is
/// re-created and no `onGeometryChange` probe is re-armed. That trade is
/// one-sided because of *when* each happens: a wash arms at most twice per
/// citation jump, and only after a reader-presented Ask's chip resolves to a
/// passage (``ReaderControlsModel/jumpToCitation(blockIndex:)``), whereas the read this
/// replaced fired once per block crossed, for as long as somebody read.
enum ReaderCitationWashSource {
    case fixed(Int?)
    case live(ReaderControlsModel)

    /// Whether the block at `index` is the one currently washed.
    @MainActor
    func washes(blockIndex index: Int) -> Bool {
        switch self {
        case .fixed(let washed):
            return washed == index
        case .live(let model):
            return model.citationWash.blockIndex == index
        }
    }
}

/// The accent-tinted wash that tells a reader arriving from a citation *where
/// they landed* (DESIGN_LANGUAGE_SPEC §Reader) — and the leaf that reads whether
/// it is on.
///
/// Drawn **behind** the prose rather than over it: a tint on top of body text
/// lowers its contrast for the two seconds a reader is most likely to be reading
/// it, which would be an accessibility regression bought with a flourish. Behind
/// it, the block reads as a highlighted passage in a book.
///
/// Under Reduce Motion the wash cross-fades instead of scaling in
/// (``ReaderMotion/washTransition(reduceMotion:)``), and both curves come from
/// ``ReaderMotion`` so the branch is assertable without rendering.
///
/// It is a `View` rather than the view modifier it replaced so that
/// ``ReaderCitationWashSource/washes(blockIndex:)`` — an observable read, when
/// the source is live — happens in *this* body and not in the block list's. See
/// ``ReaderCitationWashSource``.
///
/// Internal rather than private so a test can find the layer a row really
/// builds and ask it whether it is washed.
struct CitationWashLayer: View {

    let source: ReaderCitationWashSource
    let index: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isOn = source.washes(blockIndex: index)
        ZStack {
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
