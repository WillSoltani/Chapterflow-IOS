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

    /// Where a measured position goes. Held as a stored property rather than
    /// built inline so a test can prove the column really is wired to the
    /// reader's position sink instead of merely rendering.
    let reportTopBlock: (Int) -> Void

    /// Nothing but the `ScrollViewReader`, and the one capability it exists to
    /// hand down: carrying the column to a block.
    ///
    /// The column itself is ``ReaderScrollColumnContent``, a child rather than
    /// this body, and that split is what makes the column's observation
    /// **assertable**. `ScrollViewReader`'s content closure is `@escaping`, so
    /// nothing written inside it is evaluated when this `body` runs — this body
    /// registers **no** observation at all, and a test that wrapped it in
    /// `withObservationTracking` would report a serene green no matter what the
    /// column read. Not a hypothetical: the first version of that guard was
    /// written against this body and its positive control failed immediately,
    /// which is how the blindness was found. `ReaderColumnObservationTests`
    /// evaluates ``ReaderScrollColumnContent/body`` instead, and keeps the
    /// positive control so it cannot go quietly vacuous again.
    var body: some View {
        ScrollViewReader { proxy in
            ReaderScrollColumnContent(
                model: model,
                appearance: appearance,
                annotationModel: annotationModel,
                reportTopBlock: reportTopBlock,
                carryColumn: { anchor in
                    withAnimation(.none) { proxy.scrollTo(anchor, anchor: .top) }
                }
            )
        }
    }
}

/// The column itself: the chapter's blocks, the seek that moves them, and the
/// measurement of where they came to rest. See ``ReaderScrollColumn``.
struct ReaderScrollColumnContent: View {

    let model: ReaderControlsModel
    let appearance: ReadingAppearance
    var annotationModel: AnnotationModel?
    let reportTopBlock: (Int) -> Void

    /// Carries the column to a block — `ScrollViewReader.scrollTo`, handed down
    /// as a capability rather than reached for, so this view can be built and its
    /// `body` evaluated without a `ScrollViewProxy`.
    let carryColumn: (Int) -> Void

    var body: some View {
        let currentVariant = model.selectedVariant.rawValue
        let currentTone = model.selectedTone.rawValue

        return ScrollView {
            ReaderBlockListView(
                blocks: model.blocks,
                appearance: appearance,
                annotationModel: annotationModel,
                switchToVariantTone: { [model] vk, tk in
                    model.switchVariant(VariantKey(rawValue: vk), currentTopIndex: model.currentTopBlockIndex)
                    model.switchTone(ToneKey(rawValue: tk), currentTopIndex: model.currentTopBlockIndex)
                },
                onBlockCrossedTop: reportTopBlock,
                wash: .live(model)
            )
        }
        // The wash's state and its clock, in a leaf. NOT read here: this body
        // builds the non-lazy column, so anything it observes rebuilds every row
        // and re-arms every geometry probe when it moves (`READER-WASH-WEDGE`,
        // docs/PerfBudget.md).
        .overlay(alignment: .topLeading) { ReaderCitationWashState(model: model) }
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
        .task(id: model.pendingScrollAnchor) { await seek() }
        .onChange(of: currentVariant) { _, vk in
            annotationModel?.updateVariantTone(variant: vk, tone: currentTone)
        }
        .onChange(of: currentTone) { _, tk in
            annotationModel?.updateVariantTone(variant: currentVariant, tone: tk)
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
    private func seek() async {
        guard let anchor = model.pendingScrollAnchor else { return }
        // Asked twice, deliberately. A scroll to a block the list has not laid
        // out yet is dropped silently, and the restore case arrives before the
        // first layout. The live seeks (scrubber, jump-to-note, depth or tone
        // switch) are served by the first call; the second covers first layout.
        // Both name the same block, so the second is a no-op when the first
        // worked, and neither one publishes a position — the blocks report where
        // they actually came to rest.
        carryColumn(anchor)
        await Task.yield()
        guard !Task.isCancelled else { return }
        carryColumn(anchor)
        model.clearPendingAnchor()
    }
}

// MARK: - The wash's state, and its clock

/// A leaf that reads ``ReaderControlsModel/citationWash`` so that
/// ``ReaderScrollColumn`` does not have to.
///
/// It carries two things that used to sit on the column itself:
///
/// - **the wash's state in the accessibility tree**, on the column rather than
///   on the washed block, whose identifier is how the position journeys find a
///   chapter block by its text (see
///   ``ReaderCitationJump/Wash/columnAccessibilityIdentifier``);
/// - **its two seconds** (DESIGN_LANGUAGE_SPEC §Reader), keyed on the arm token
///   so a second jump to the block already washed restarts the wait instead of
///   inheriting the tail of the first one. `.task` is cancelled with the view, so
///   nothing survives the reader closing.
///
/// Both read the armed wash, and reading it *in the column's body* was
/// `READER-WASH-WEDGE`: an observed value that moves invalidates the view that
/// read it, and the view that read it built a deliberately non-lazy column of
/// every block in the chapter. Here the read is a 1 pt overlay, and rebuilding
/// it costs a `Color.clear`.
///
/// **What it deliberately does not do is add an accessibility element.** The
/// identifier goes on a bare `Color.clear`, with no `.accessibilityElement()`:
/// promoting a 1 pt unlabelled view into a focusable element would put an
/// announce-nothing stop at the top of every chapter for VoiceOver, which is a
/// real cost paid for a test hook. The trade that buys is stated rather than
/// hidden — whether XCUI can query an identifier carried this way is
/// **unverified**: no UI lane drives a citation jump, which needs a streamed Ask
/// answer citing the chapter on screen after a passage Ask (see
/// ``ReaderControlsModel/jumpToCitation(blockIndex:)``). The state is still
/// carried by the shipped view rather than existing only in a value type.
///
/// It is 1 pt rather than full-size because a full-size overlay over the column
/// would sit in front of the block elements `JourneyRobot.placement(of:)` reads.
/// Hit testing is off: it is a label, not a target.
///
/// Paginated reading overlays the same leaf on its pager
/// (`ReaderControlSurface`), so a wash painted on a page fades on the same clock.
struct ReaderCitationWashState: View {

    let model: ReaderControlsModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let wash = model.citationWash
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityIdentifier(wash.columnAccessibilityIdentifier)
            .task(id: wash.token) {
                guard wash.isWashing else { return }
                try? await Task.sleep(for: ReaderCitationJump.washDuration)
                guard !Task.isCancelled else { return }
                withTransaction(ReaderMotion.washTransaction(reduceMotion: reduceMotion)) {
                    model.clearCitationWash()
                }
            }
    }
}
