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
/// reader moving through the chapter, and the only record of where they are is
/// ``currentPage`` — so this view writes every page change through that binding
/// and nothing else, and the binding it is handed
/// (`ReaderControlSurface.pageSelection`) is what reports the block the page
/// starts on. Before that this view was handed a page number and no way back to
/// a block, and a reader could page through a whole chapter while the product
/// recorded that they never left the first one
/// (`READER-PAGEMODE-POSITION-DEAD`).
///
/// Nothing here decides what a page *means* in blocks: ``ReaderPagination`` is
/// the one map, read by this view for its content and by the control surface for
/// the position, so a page and a block index can never name two different places.
public struct ReaderPaginatedView: View {
    private let blocks: [ReaderBlock]
    private let pagination: ReaderPagination
    private let appearance: ReadingAppearance

    /// The page on screen.
    ///
    /// Internal rather than private so a test can drive the same write a swipe
    /// makes — `TabView` writing its selection — and prove the reader's measured
    /// position follows it, without a simulator.
    @Binding var currentPage: Int

    public init(
        blocks: [ReaderBlock],
        pagination: ReaderPagination,
        currentPage: Binding<Int>,
        appearance: ReadingAppearance
    ) {
        self.blocks = blocks
        self.pagination = pagination
        self._currentPage = currentPage
        self.appearance = appearance
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $currentPage) {
                ForEach(0..<pagination.pageCount, id: \.self) { index in
                    ScrollView {
                        ReaderBlockListView(blocks: pageBlocks(index), appearance: appearance)
                    }
                    .background(appearance.colors.pageBg)
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(appearance.colors.pageBg)

            if pagination.pageCount > 1 {
                pageIndicator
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

    private var pageIndicator: some View {
        HStack(spacing: .cfSpacing4) {
            ForEach(0..<pagination.pageCount, id: \.self) { index in
                Circle()
                    .fill(index == currentPage ? Color.cfAccent : Color.cfSeparator)
                    .frame(
                        width: index == currentPage ? 7 : 5,
                        height: index == currentPage ? 7 : 5
                    )
                    .animation(.spring(duration: 0.2), value: currentPage)
            }
        }
        .padding(.vertical, .cfSpacing8)
        .padding(.horizontal, .cfSpacing16)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, .cfSpacing32)
        .accessibilityLabel("Page \(currentPage + 1) of \(pagination.pageCount)")
        .accessibilityValue("\(currentPage + 1)")
    }
}
#endif
