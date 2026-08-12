#if os(iOS)
import SwiftUI
import Models
import DesignSystem

/// A page-based reading view where each page contains one chapter section.
///
/// Sections are delimited by `ReaderBlock.heading` entries. Swipe left or
/// right to advance through pages — same content as the scroll view, arranged
/// for a focused, page-at-a-time reading experience.
///
/// **Paging is reading, so paging reports a position.** Turning a page is the
/// reader moving through the chapter, and before this view could say which block
/// a page starts on, a reader could page through a whole chapter while the
/// product recorded that they never left the first one
/// (`READER-PAGEMODE-POSITION-DEAD`).
///
/// It reports through two writes, and both of them are measurements of a page
/// that is already on screen:
///
/// - **A swipe** is `TabView` writing ``currentPage`` after the turn, and the
///   binding it is handed (`ReaderControlSurface.pageSelection`) reports the
///   block that page starts on.
/// - **Any page on screen**, however it got there, is measured from its own
///   rendered frame (``ReaderVisiblePageProbe``) and reported through
///   ``reportPageOnScreen``. This is what carries a *seek*: the app writes the
///   selection itself and `TabView` never writes it back, so without a rendered
///   signal the only thing left to report would be the page the seek asked for —
///   a position the reader may not be at.
///
/// Nothing here decides what a page *means* in blocks: ``ReaderPagination`` is
/// the one map, read by this view for its content and by the control surface for
/// the position, so a page and a block index can never name two different places.
public struct ReaderPaginatedView: View {
    private let blocks: [ReaderBlock]
    private let pagination: ReaderPagination
    private let appearance: ReadingAppearance

    /// The page the pager is selected on.
    ///
    /// Internal rather than private so a test can drive the same write a swipe
    /// makes — `TabView` writing its selection — and prove the reader's measured
    /// position follows it, without a simulator.
    @Binding var currentPage: Int

    /// The page measured to be in front of the reader, or `nil` before the
    /// pager has laid out. Drives the page indicator, which therefore shows a
    /// page the reader is on rather than one the pager was asked for.
    @State private var pageOnScreen: Int?

    /// The pager's own frame in the window, handed down to each page so it can
    /// tell whether it is the one in front of the reader.
    @State private var pagerFrame: CGRect = .zero

    /// Where the page the reader can actually see is reported.
    ///
    /// Held as a stored property rather than built inline so a test can prove
    /// the pager really is wired to the reader's position sink instead of merely
    /// rendering.
    let reportPageOnScreen: (Int) -> Void

    public init(
        blocks: [ReaderBlock],
        pagination: ReaderPagination,
        currentPage: Binding<Int>,
        appearance: ReadingAppearance,
        reportPageOnScreen: @escaping (Int) -> Void
    ) {
        self.blocks = blocks
        self.pagination = pagination
        self._currentPage = currentPage
        self.appearance = appearance
        self.reportPageOnScreen = reportPageOnScreen
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $currentPage) {
                ForEach(0..<pagination.pageCount, id: \.self) { index in
                    ScrollView {
                        ReaderBlockListView(blocks: pageBlocks(index), appearance: appearance)
                    }
                    .background(appearance.colors.pageBg)
                    .reportsVisiblePage(index: index, inPager: pagerFrame) { page in
                        pageOnScreen = page
                        reportPageOnScreen(page)
                    }
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // The pager's own frame, measured where the pager is built. Each
            // page is hosted separately by `TabView(.page)` and cannot see a
            // coordinate space named here, so the window is the one space the
            // two can be compared in.
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                pagerFrame = frame
            }
            .background(appearance.colors.pageBg)

            if pagination.pageCount > 1, let pageOnScreen {
                pageIndicator(pageOnScreen)
            }
        }
        .readerAppearance(appearance)
    }

    // MARK: - Page content

    private func pageBlocks(_ page: Int) -> [ReaderBlock] {
        let range = pagination.blockIndices(onPage: page)
        guard range.lowerBound >= 0, range.upperBound <= blocks.count else { return [] }
        return Array(blocks[range])
    }

    // MARK: - Page indicator

    /// Which page the reader is on, shown for the page that is **measured** to
    /// be in front of them rather than the one the pager was last asked for.
    ///
    /// It is therefore absent until the first page has been measured — a beat,
    /// on the first layout — because "not measured yet" is not "page one"
    /// (AGENTS §15). Reading a selection the pager may not have adopted would
    /// make the dots the only thing on the screen still willing to state a
    /// position nothing confirmed.
    ///
    /// It is one accessibility element rather than a row of unlabelled circles,
    /// so VoiceOver announces "Page 2 of 3" instead of skipping the reader's
    /// only indication of where they are in the chapter.
    private func pageIndicator(_ page: Int) -> some View {
        HStack(spacing: .cfSpacing4) {
            ForEach(0..<pagination.pageCount, id: \.self) { index in
                Circle()
                    .fill(index == page ? Color.cfAccent : Color.cfSeparator)
                    .frame(
                        width: index == page ? 7 : 5,
                        height: index == page ? 7 : 5
                    )
                    .animation(.spring(duration: 0.2), value: page)
            }
        }
        .padding(.vertical, .cfSpacing8)
        .padding(.horizontal, .cfSpacing16)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, .cfSpacing32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(page + 1) of \(pagination.pageCount)")
        .accessibilityValue("\(page + 1)")
    }
}
#endif
