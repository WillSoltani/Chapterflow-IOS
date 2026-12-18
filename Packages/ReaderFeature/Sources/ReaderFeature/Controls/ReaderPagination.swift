import Foundation
import Models

/// The one mapping between a chapter's blocks and the pages paginated reading
/// shows them on.
///
/// Paginated reading used to be handed a page number and nothing else, so no
/// code could answer "which block is the reader on?" while they paged through a
/// chapter — the whole of `READER-PAGEMODE-POSITION-DEAD`. Both directions of
/// the mapping live here, and both the paginated view and the control surface
/// read them from the same value, so a page and a block index can never mean two
/// different places in the chapter.
///
/// Pages break on headings, matching what a reader sees: each section of the
/// chapter is a page.
public struct ReaderPagination: Sendable, Equatable {

    /// The block index each page starts at, in page order. Always non-empty:
    /// an empty chapter is one empty page starting at block 0.
    public let firstBlockIndices: [Int]

    /// The number of blocks on each page, in page order.
    public let blockCounts: [Int]

    /// Splits `blocks` into pages, one page per heading-delimited section.
    public init(blocks: [ReaderBlock]) {
        var starts: [Int] = []
        var counts: [Int] = []
        var currentCount = 0

        for (index, block) in blocks.enumerated() {
            if case .heading = block, currentCount > 0 {
                counts.append(currentCount)
                currentCount = 0
            }
            if currentCount == 0 { starts.append(index) }
            currentCount += 1
        }
        if currentCount > 0 { counts.append(currentCount) }

        if starts.isEmpty {
            starts = [0]
            counts = [0]
        }
        self.firstBlockIndices = starts
        self.blockCounts = counts
    }

    /// The number of pages. Never zero.
    public var pageCount: Int { firstBlockIndices.count }

    /// The block index the given page starts at — the block a reader sees at the
    /// top of the page once it has been turned to.
    ///
    /// Out-of-range pages clamp rather than trap: a page index always comes from
    /// a `TabView` selection, and a stale selection during a content rebuild must
    /// not crash the reader.
    public func firstBlockIndex(ofPage page: Int) -> Int {
        guard !firstBlockIndices.isEmpty else { return 0 }
        let clamped = max(0, min(page, firstBlockIndices.count - 1))
        return firstBlockIndices[clamped]
    }

    /// The page holding the given block index — the page a seek to that block
    /// has to turn to.
    public func page(containingBlock blockIndex: Int) -> Int {
        guard firstBlockIndices.count > 1 else { return 0 }
        // Pages are ordered and contiguous, so the page is the last one whose
        // first block is at or before the target.
        var page = 0
        for (index, start) in firstBlockIndices.enumerated() where start <= blockIndex {
            page = index
        }
        return page
    }

    /// The block indices on the given page, in reading order.
    public func blockIndices(onPage page: Int) -> Range<Int> {
        guard !firstBlockIndices.isEmpty else { return 0..<0 }
        let clamped = max(0, min(page, firstBlockIndices.count - 1))
        let start = firstBlockIndices[clamped]
        return start..<(start + blockCounts[clamped])
    }
}
