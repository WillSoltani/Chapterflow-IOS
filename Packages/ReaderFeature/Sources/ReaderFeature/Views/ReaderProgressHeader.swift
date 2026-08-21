import SwiftUI
import DesignSystem

/// Everything on the reader screen that changes when the reader's **position**
/// changes — and the only place the screen observes that position.
///
/// ## Why this is a view of its own
///
/// The reader's position is measured from rendered frames (WP-READER-SEEK-01),
/// so it is reported once per block crossed while a finger is dragging the
/// reading column. Every SwiftUI view whose `body` *reads* that position — the
/// read percentage, the minutes left, or the position itself — is invalidated by
/// each of those reports, and is rebuilt along with everything it builds.
///
/// `ReaderView.loadedView` used to read all three, so a drag rebuilt the whole
/// reader, including `ReaderControlSurface` and the chapter's block list under
/// the moving finger — once per block crossed, for as long as the reader kept
/// reading.
///
/// Reading the position **here** keeps that invalidation inside a progress bar
/// and two badges. Measured (WP-READER-STALL-01, docs/PerfBudget.md): the
/// column's body is built **once** for a whole reading session with this in
/// place, against once per measured report without it.
///
/// It is worth being exact about what this is *not*. It was written as the fix
/// for `READER-SCROLL-STALL` and it is not: with it in place the stall was
/// measured again, unchanged — nothing was rebuilding, and the main thread was
/// inside the lazy stack's own size estimation. The stall is fixed in
/// ``ReaderBlockListView``. This stands on its own worth.
///
/// The rule this view exists to keep is small enough to state: *nothing that
/// builds the reading column may read the reader's measured position.*
/// `ReaderPositionSignalTests` pins both halves — that this view observes the
/// whole position, and that `ReaderView` no longer does.
struct ReaderProgressHeader: View {

    let readerModel: ReaderModel
    let controlsModel: ReaderControlsModel
    let appearance: ReadingAppearance

    var body: some View {
        VStack(spacing: 0) {
            ReadingProgressBar(
                readPercent: readerModel.readPercent,
                timeLeftMinutes: controlsModel.timeLeftMinutes
            )
            // Two-axis completion badges — shown when at least one axis is active.
            if readerModel.isKnowledgeComplete || readerModel.applicationState != .none {
                HStack {
                    ChapterCompletionBadgesView(
                        isKnowledgeComplete: readerModel.isKnowledgeComplete,
                        applicationState: readerModel.applicationState
                    )
                    Spacer()
                }
                .padding(.horizontal, .cfSpacing16)
                .padding(.vertical, .cfSpacing8)
                .background(appearance.colors.pageBg)
            }
        }
        // The whole position, not just the block index. A depth or tone switch
        // rebuilds the chapter under a preserved index, so the same block is a
        // different fraction of the chapter afterwards — an observer of the index
        // alone never fired, and the progress bar and the quiz CTA went on
        // showing a percentage of a chapter length that no longer existed while
        // the scrubber, derived live from the same model, showed the true one.
        //
        // It sits on this view rather than on `ReaderView` for the reason in the
        // type's own documentation: observing it is what makes a view rebuild on
        // every measured report, and this is the cheapest view in the reader that
        // has to.
        .onChange(of: controlsModel.measuredPosition) { _, position in
            readerModel.didScrollToBlock(
                position.blockIndex,
                blockCount: position.blockCount,
                chapterId: controlsModel.resolvedChapter.chapterId
            )
        }
    }
}

/// The reader's persistent contents sidebar, at regular width.
///
/// Wrapped for the same reason as ``ReaderProgressHeader``: it renders the read
/// percentage, so reading that percentage inside `ReaderView.loadedView` would
/// rebuild the whole reader — sidebar, control surface and block list — once per
/// block the reader crosses on iPad, which is `READER-SCROLL-STALL` again with
/// the sidebar open.
struct ReaderContentsSidebar: View {

    let navModel: ChapterNavModel
    let readerModel: ReaderModel

    var body: some View {
        TableOfContentsView(
            model: navModel,
            currentReadPercent: readerModel.readPercent,
            isSheet: false
        )
        .frame(width: 300)
        .background(Color.cfSecondaryBackground)
    }
}
