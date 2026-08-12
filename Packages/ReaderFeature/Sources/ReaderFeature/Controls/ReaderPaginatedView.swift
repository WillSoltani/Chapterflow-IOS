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
/// **Paging is reading, so paging reports a position.** Every page change —
/// a swipe, or a seek the control surface turns into a page — reports the first
/// block index of the page now on screen through ``reportTopBlock``, the same
/// sink the scrolling column reports through. Before that this view was handed a
/// page binding and nothing else, and a reader could page through a whole
/// chapter while the product recorded that they never left the first block
/// (`READER-PAGEMODE-POSITION-DEAD`).
///
/// The reported block is the page's **first** block: it is the block at the top
/// of what the page turn actually brought on screen. A page taller than the
/// screen scrolls inside itself, and that further movement is not measured here —
/// the reported position is a floor the reader has demonstrably reached, never
/// an estimate of how much of the page they went on to read.
public struct ReaderPaginatedView: View {
    private let blocks: [ReaderBlock]
    private let pagination: ReaderPagination
    @Binding private var currentPage: Int
    private let appearance: ReadingAppearance

    /// Called with the block index at the top of the page now on screen.
    let reportTopBlock: (Int) -> Void

    public init(
        blocks: [ReaderBlock],
        pagination: ReaderPagination,
        currentPage: Binding<Int>,
        appearance: ReadingAppearance,
        reportTopBlock: @escaping (Int) -> Void
    ) {
        self.blocks = blocks
        self.pagination = pagination
        self._currentPage = currentPage
        self.appearance = appearance
        self.reportTopBlock = reportTopBlock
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
        // The reader has been carried somewhere: say so, whoever turned the page.
        .onChange(of: currentPage) { _, page in
            reportTopBlock(pagination.firstBlockIndex(ofPage: page))
        }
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
