import Foundation
import Testing
@testable import ReaderFeature

// MARK: - The block and the column, compared in the window

/// WP-READER-STALL-01 — the space the reader's position is measured in.
///
/// The rule is ``ReaderPositionSignalTests``'; this file pins the two-frame form
/// of it, which is how the reading column actually asks. A block measures its
/// own frame in the **window** and is compared against the column's frame,
/// measured where the column is built and handed down — the same shape
/// ``ReaderVisiblePageProbe`` uses, and adopted for the same kind of reason:
/// written the other way, each block resolved a coordinate space *named on the
/// scroll view it was inside*, so the per-block hot path of a scroll depended on
/// the geometry of the container being sized. It was measured **not** to be what
/// `READER-SCROLL-STALL` was (docs/PerfBudget.md); it is kept on its own merits,
/// and the column frame it introduces is what the end-of-chapter gutter needs.
///
/// Split from `ReaderPositionSignalTests` for file length only; the rule and its
/// cases are the same ones.
@Suite("Reader position — measured in the window")
struct ReaderTopBlockProbeWindowTests {

    /// The reading line rule, applied to the two window frames the reader
    /// actually has: the block's, and the column's.
    ///
    /// The column is measured where it is built and handed down, rather than
    /// each block resolving a coordinate space named on the scroll view it is
    /// inside — the shape `READER-SCROLL-STALL` turned on (docs/PerfBudget.md).
    /// The rule itself is unchanged, so this is the same arithmetic as the cases
    /// above with the column's own origin subtracted first.
    @Test("a block on the reading line of a column measured in the window is reported")
    func blockOnTheReadingLineOfAWindowMeasuredColumn() {
        let column = CGRect(x: 0, y: 141.3, width: 402, height: 732.7)
        let onTheLine = CGRect(
            x: 0,
            y: column.minY + ReaderTopBlockProbe.columnTopInset,
            width: 402,
            height: 120
        )
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(onTheLine, inColumn: column))
        #expect(
            ReaderTopBlockProbe.isAtTopReadingLine(
                onTheLine.offsetBy(dx: 0, dy: 200),
                inColumn: column
            ) == false,
            "a block 200 pt further down the window is not on the reading line"
        )
    }

    /// The 8 pt sliver again, in the window — the geometry this whole defect
    /// turned on has to survive the change of space it is measured in.
    @Test("the 8 pt sliver case holds when the block and the column are window frames")
    func sliverCaseHoldsInTheWindow() {
        let column = CGRect(x: 0, y: 141.3, width: 402, height: 732.7)
        let sliverOfPreviousBlock = CGRect(x: 0, y: column.minY - 32, width: 402, height: 40)
        let seekedTo = CGRect(x: 0, y: column.minY + 8, width: 402, height: 96)

        #expect(sliverOfPreviousBlock.maxY == seekedTo.minY, "blocks are laid out contiguously")
        #expect(
            ReaderTopBlockProbe.isAtTopReadingLine(sliverOfPreviousBlock, inColumn: column) == false
        )
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(seekedTo, inColumn: column))
    }

    /// A column that has not been laid out yet has no reading line, and
    /// "not measured" is not "the top of the chapter" (AGENTS §15). Drop the
    /// height guard and every block of a chapter claims the reader on the first
    /// frame, because a `.zero` column puts the reading line at the window's top.
    @Test("no block is reported against a column that has not been laid out")
    func unmeasuredColumnReportsNothing() {
        let block = CGRect(x: 0, y: 141.3, width: 402, height: 120)
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(block, inColumn: .zero) == false)
    }

}
