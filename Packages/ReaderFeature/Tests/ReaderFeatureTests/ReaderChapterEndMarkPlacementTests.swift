import Foundation
import Testing
@testable import ReaderFeature

// MARK: - Where the end-of-chapter mark is allowed to be

/// WP-READER-03 — the placement rule for ``ReaderChapterEndMark``, and the
/// defect it replaced.
///
/// ## The defect
///
/// The mark shipped as `.overlay { ReaderChapterEndMark() }` on
/// ``ReaderEndGutter``, centred in the gutter's own frame. But
/// ``ReaderLastRowLayout`` places the gutter and the last block **both at the
/// row's top edge**, so the mark's centre landed roughly
/// `height(forColumnHeight:) / 2` below the last block's *top* — not below the
/// block. Whenever the last block was taller than about half a column the
/// asterism and its rule fell inside the block's own vertical extent, and
/// because the subview order is gutter-then-block and blocks carry no opaque
/// background of their own (the page colour is on the column), the mark showed
/// through between the lines of the closing paragraph. On a ~600 pt reading
/// column that threshold is ~282 pt of last block, which a nine-line paragraph
/// at an accessibility text size clears comfortably — and this package's
/// acceptance names AX3 with "no clipped/overlapping text".
///
/// Nothing saw it. `ReaderEndGutterTests` grades the size rules at last-block
/// heights of 6, 12 and 13 pt and renders nothing; the chapter-tail render lane
/// used a single short `Text` at the default size.
///
/// ## What replaced it
///
/// ``ReaderEndGutter/markTop(rowHeight:lastBlockHeight:markHeight:)``, called by
/// the layout with the block height it has already measured. This file grades
/// that rule; `ReaderCraftSnapshotTests.theEndMarkStaysOffTheProseOfATallLastBlock`
/// is the rendered half, and it is the half that can see the *composition* stop
/// calling this rule. Neither is sufficient alone.
@Suite("The chapter-end mark never lands on the prose")
struct ReaderChapterEndMarkPlacementTests {

    /// iPhone 17 Pro, the geometry every number in `ReaderEndGutterTests` and in
    /// docs/PerfBudget.md is quoted at.
    private static let columnHeight: CGFloat = 732.7

    /// The gutter for that column: 696.7 pt.
    private static var gutterHeight: CGFloat { ReaderEndGutter.height(forColumnHeight: columnHeight) }

    /// The mark's natural height: one 4 pt dot + `cfSpacing16` + a 1 pt rule.
    private static let markHeight: CGFloat = 21

    /// Every last-block height this suite runs, from a one-line closing sentence
    /// to a block taller than the whole column. 380 and 500 are the two that
    /// matter most: both are past the old centring position and neither was
    /// covered by any lane before this one.
    private static let lastBlockHeights: [CGFloat] = [12, 24, 44, 120, 280, 380, 500, 696.7, 732.7, 1_100]

    private static func rowHeight(lastBlockHeight: CGFloat) -> CGFloat {
        ReaderEndGutter.lastRowHeight(gutterHeight: gutterHeight, lastBlockHeight: lastBlockHeight)
    }

    // MARK: - The floor

    /// The rule the defect broke, at every height: the mark's **top** edge starts
    /// a full clearance below the last block's **bottom** edge, so no part of it
    /// is ever inside the paragraph.
    @Test(
        "the mark starts below the last block, at every last-block height",
        arguments: lastBlockHeights
    )
    func theEndMarkStaysBelowTheLastBlock(lastBlockHeight: CGFloat) {
        let top = ReaderEndGutter.markTop(
            rowHeight: Self.rowHeight(lastBlockHeight: lastBlockHeight),
            lastBlockHeight: lastBlockHeight,
            markHeight: Self.markHeight
        )
        #expect(
            top >= lastBlockHeight,
            "the mark begins inside the last block — this is the defect itself"
        )
        #expect(
            top >= lastBlockHeight + ReaderEndGutter.markClearance,
            "the mark is crowded against the chapter's last line"
        )
    }

    /// And the composition this replaced, stated as the fact it is: at 380 pt the
    /// centred-in-the-gutter position is **inside** the block. Without this the
    /// sweep above could pass on a rule that never had anything to fix.
    @Test("the centred-in-the-gutter position really was inside a tall last block")
    func theOldCentredPositionWasInsideTheProse() {
        let tallLastBlock: CGFloat = 380
        let centredInTheGutter = (Self.gutterHeight - Self.markHeight) / 2
        #expect(
            centredInTheGutter < tallLastBlock,
            "if this is not inside the block there was no defect to fix"
        )
        #expect(
            ReaderEndGutter.markTop(
                rowHeight: Self.rowHeight(lastBlockHeight: tallLastBlock),
                lastBlockHeight: tallLastBlock,
                markHeight: Self.markHeight
            ) > centredInTheGutter,
            "the shipped rule did not move the mark down out of the block"
        )
    }

    // MARK: - The ceiling, and which one gives way

    /// A short last block leaves a whole band, and the mark rests in it clear of
    /// where `ChapterEndCTA` floats. A mark under that panel is a mark nobody
    /// sees, which is why the gutter's overlay was centred in the first place.
    @Test(
        "with room to spare the mark stays out of the chapter-end panel",
        arguments: [12.0, 24.0, 44.0, 120.0] as [CGFloat]
    )
    func theEndMarkStaysAboveTheChapterEndPanel(lastBlockHeight: CGFloat) {
        let row = Self.rowHeight(lastBlockHeight: lastBlockHeight)
        let top = ReaderEndGutter.markTop(
            rowHeight: row,
            lastBlockHeight: lastBlockHeight,
            markHeight: Self.markHeight
        )
        #expect(top + Self.markHeight <= row - ReaderEndGutter.chapterEndCTAReserve)
    }

    /// And when the two cannot both hold — a last block tall enough that the
    /// clear band is shorter than the panel's reserve — **the prose wins**. The
    /// mark is decorative and accessibility-hidden, so losing it behind a panel
    /// costs an ornament; drawing it through body text costs legibility.
    @Test("a tall last block gives up the panel clearance, never the prose clearance")
    func proseClearanceWinsWhenTheBandRunsOut() {
        let lastBlockHeight: CGFloat = 500
        let row = Self.rowHeight(lastBlockHeight: lastBlockHeight)
        let top = ReaderEndGutter.markTop(
            rowHeight: row,
            lastBlockHeight: lastBlockHeight,
            markHeight: Self.markHeight
        )
        #expect(
            top + Self.markHeight > row - ReaderEndGutter.chapterEndCTAReserve,
            "the band is supposed to have run out at this height or this case proves nothing"
        )
        #expect(top == lastBlockHeight + ReaderEndGutter.markClearance)
    }

    // MARK: - No blank tail, no mark

    /// Past the gutter's own height the row **is** the last block
    /// (``ReaderEndGutter/lastRowHeight(gutterHeight:lastBlockHeight:)``) and
    /// there is no empty page to mark. The rule then names a position past the
    /// row's bottom edge, so the mark is laid out beyond the end of the scroll
    /// view's content and the reader never sees it — which is the honest answer
    /// rather than a special case.
    @Test(
        "a last block that fills the column leaves no mark on the page",
        arguments: [696.7, 732.7, 1_100.0] as [CGFloat]
    )
    func aFullColumnLastBlockPlacesTheMarkPastTheRow(lastBlockHeight: CGFloat) {
        let row = Self.rowHeight(lastBlockHeight: lastBlockHeight)
        #expect(row == lastBlockHeight, "at this height the row is the block, or this case is misnamed")
        #expect(
            ReaderEndGutter.markTop(
                rowHeight: row,
                lastBlockHeight: lastBlockHeight,
                markHeight: Self.markHeight
            ) >= row
        )
    }

    // MARK: - The shape of the rule

    /// The mark only ever moves **down** as the last block grows. A rule that
    /// went back up somewhere would be a rule that re-entered the prose there,
    /// and a sweep of heights cannot rule that out on its own.
    @Test("the mark's position never moves back up as the last block grows")
    func placementIsMonotonicInTheBlockHeight() {
        var previous = -CGFloat.greatestFiniteMagnitude
        for height in stride(from: 0.0 as CGFloat, through: 900, by: 3.5) {
            let top = ReaderEndGutter.markTop(
                rowHeight: Self.rowHeight(lastBlockHeight: height),
                lastBlockHeight: height,
                markHeight: Self.markHeight
            )
            #expect(top >= previous, "the mark moved back up at a last block of \(height) pt")
            previous = top
        }
    }

    /// The reserve is a composed number, not a guess, and the clearance is the
    /// reader's own largest spacing step. Both are pinned so a silent change to
    /// either shows up as a change to this rule rather than as a quiet restyle.
    @Test("the placement constants are the documented ones")
    func placementConstantsAreTheDocumentedOnes() {
        #expect(ReaderEndGutter.markClearance == 48)
        #expect(ReaderEndGutter.chapterEndCTAReserve == 180)
        #expect(ReaderEndGutter.markRestFraction == 0.62)
    }
}
