import SwiftUI
import Models
import DesignSystem

/// The reader's continuous scrolling column: the chapter's blocks, the seek that
/// moves them, and the measurement of where they came to rest.
///
/// Extracted from `ReaderControlSurface` so that the one place a scroll position
/// is measured and the one place a seek is executed sit next to each other and
/// can be tested as a unit.
///
/// ## Two mechanisms, one direction each
///
/// - **Moving the reader** is `ScrollViewReader.scrollTo`, which is measured to
///   work: WP-JOURNEY-01 watched it carry a chapter's blocks 139.7 pt inside an
///   unmoved column.
/// - **Reading where the reader is** is the rendered frame of the blocks
///   themselves (``ReaderTopBlockProbe``), reported through ``reportTopBlock``.
///
/// The two used to be `.scrollPosition(id:)`, doing both, and it did the second
/// one only for gestures: a programmatic `scrollTo` moved the content without
/// ever republishing the binding, so all four of the app's seeks — the chapter
/// scrubber, the saved-position restore, the highlights list's jump-to-note and
/// a depth/tone switch — moved the reader while the read percentage, the banked
/// reading time and the durable position stayed where the chapter opened
/// (`READER-SEEK-DEAD`). Measuring the content instead of trusting the binding
/// makes every one of them report, with no per-path special case.
struct ReaderScrollColumn: View {

    let model: ReaderControlsModel
    let appearance: ReadingAppearance
    var annotationModel: AnnotationModel?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Where a measured position goes. Held as a stored property rather than
    /// built inline so a test can prove the column really is wired to the
    /// reader's position sink instead of merely rendering.
    let reportTopBlock: (Int) -> Void

    var body: some View {
        let currentVariant = model.selectedVariant.rawValue
        let currentTone = model.selectedTone.rawValue
        // The wash the citation jump armed, on the block it was *measured* to
        // land on. Read here rather than inside the list so the identifier and
        // the tint come from one value.
        let citation = model.citationJump

        return ScrollViewReader { proxy in
            ScrollView {
                ReaderBlockListView(
                    blocks: model.blocks,
                    appearance: appearance,
                    annotationModel: annotationModel,
                    switchToVariantTone: { [model] vk, tk in
                        model.switchVariant(VariantKey(rawValue: vk), currentTopIndex: model.currentTopBlockIndex)
                        model.switchTone(ToneKey(rawValue: tk), currentTopIndex: model.currentTopBlockIndex)
                    },
                    onBlockCrossedTop: reportTopBlock,
                    washedBlockIndex: citation.washedBlockIndex
                )
            }
            // The wash's state, in the accessibility tree, on the column — not
            // on the washed block, whose identifier is how the position
            // journeys find a chapter block by its text.
            .accessibilityIdentifier(citation.columnAccessibilityIdentifier)
            // Two seconds, then it fades (DESIGN_LANGUAGE_SPEC §Reader). Keyed
            // on the arm token so a second jump to the same block restarts the
            // wait instead of inheriting the tail of the first one. `.task` is
            // cancelled with the view, so nothing survives the reader closing.
            .task(id: citation.washToken) {
                guard citation.isWashing else { return }
                try? await Task.sleep(for: ReaderCitationJump.washDuration)
                guard !Task.isCancelled else { return }
                withTransaction(ReaderMotion.washTransaction(reduceMotion: reduceMotion)) {
                    model.clearCitationWash()
                }
            }
            // Names the space every block's reading-line test resolves in, so a
            // block's offset below the line is computed in the same layout pass
            // that placed it — exact even while the column itself is moving.
            // Nothing here observes the column's frame: a `@State` written from
            // the column's own geometry rebuilds the whole non-lazy column on
            // every frame of every column move (docs/PerfBudget.md,
            // `READER-CLOSE-WEDGE`).
            .coordinateSpace(ReaderTopBlockProbe.coordinateSpace)
            .background(appearance.colors.pageBg)
            .readerAppearance(appearance)
            .task(id: model.pendingScrollAnchor) { await seek(proxy) }
            .onChange(of: currentVariant) { _, vk in
                annotationModel?.updateVariantTone(variant: vk, tone: currentTone)
            }
            .onChange(of: currentTone) { _, tk in
                annotationModel?.updateVariantTone(variant: currentVariant, tone: tk)
            }
        }
    }

    // MARK: - Seeking

    /// Carries the column to ``ReaderControlsModel/pendingScrollAnchor``.
    ///
    /// Driven by `.task(id:)` rather than `.onChange` because the anchor is
    /// routinely already set when this view is first built: `ReaderModel`
    /// restores the saved reading position while the chapter is still loading,
    /// so an `onChange` observer — which only ever sees *subsequent* values —
    /// never fired for it and the reader was returned to the top of a chapter
    /// they were half way through. `.task(id:)` runs for the value present at
    /// mount as well as for every later one.
    private func seek(_ proxy: ScrollViewProxy) async {
        guard let anchor = model.pendingScrollAnchor else { return }
        // Asked twice, deliberately. A scroll to a block the list has not laid
        // out yet is dropped silently, and the restore case arrives before the
        // first layout. The live seeks (scrubber, jump-to-note, depth or tone
        // switch) are served by the first call; the second covers first layout.
        // Both name the same block, so the second is a no-op when the first
        // worked, and neither one publishes a position — the blocks report where
        // they actually came to rest.
        withAnimation(.none) { proxy.scrollTo(anchor, anchor: .top) }
        await Task.yield()
        guard !Task.isCancelled else { return }
        withAnimation(.none) { proxy.scrollTo(anchor, anchor: .top) }
        model.clearPendingAnchor()
    }
}
