import Foundation
@testable import ReaderFeature

// MARK: - A model of the reading column, declared as one

/// Arithmetic that reproduces how `ReaderBlockListView` stacks its rows into a
/// scrolling column — **a model of the layout, not the layout**.
///
/// `ReaderBlockListView` pads its content by `columnTopInset` at both ends and
/// stacks the blocks with no spacing between them, and the last row is grown to
/// ``ReaderEndGutter/lastRowHeight(gutterHeight:lastBlockHeight:)``. That is
/// enough to say where the last block comes to rest at maximum scroll without a
/// device, which is what lets the *size decision* be graded in a unit lane at
/// all.
///
/// It lives in this file, rather than at the foot of `ReaderEndGutterTests.swift`
/// where it was written, because that file reached the 600-line strict bound:
/// extracted, not exempted. It lives in the **test target**, rather than on
/// `ReaderEndGutter`, for two reasons. Production never needs it — SwiftUI
/// computes the column's content size and its maximum scroll, not this app —
/// and a model API that nothing in production calls, sitting next to the rules
/// that production does call, reads as part of the shipped layout when it is
/// not (AGENTS §3). Naming it a model,
/// in the target that consumes it, is the honest shape.
///
/// It is not the only thing standing behind the guarantee, and neither this file
/// nor `ReaderEndGutterTests` claims it is:
/// `ReaderPositionPathsJourneyTests.testReadingTheChapterByDraggingCarriesTheReaderToItsEnd`
/// asserts the same two halves against the composition that actually ships, on
/// device.
enum ReadingColumnLayoutModel {

    /// Where the last block's top edge comes to rest at maximum scroll, measured
    /// from the top of the visible column — the number both halves of the
    /// guarantee are stated in.
    ///
    /// `<= ReaderTopBlockProbe.columnTopInset` is "the last block can reach the
    /// reading line"; `>= 0` is "the last block is still on screen when it
    /// does". The model is the list's own layout: `columnTopInset` of top
    /// padding, every block but the last, the last row, `columnTopInset` of
    /// bottom padding.
    static func lastBlockTopAtMaxScroll(
        columnHeight: CGFloat,
        blocksHeight: CGFloat,
        lastBlockHeight: CGFloat,
        lastRowHeight: CGFloat,
        bottomInset: CGFloat = ReaderTopBlockProbe.columnTopInset
    ) -> CGFloat {
        let inset = ReaderTopBlockProbe.columnTopInset
        let blocksAboveTheLast = blocksHeight - lastBlockHeight
        let contentHeight = inset + blocksAboveTheLast + lastRowHeight + bottomInset
        let maxScroll = max(0, contentHeight - columnHeight)
        return inset + blocksAboveTheLast - maxScroll
    }

    /// The last block's resting frame in the reading column's own coordinate
    /// space — the frame ``ReaderTopBlockProbe/isAtTopReadingLine(_:)`` is
    /// handed in production.
    ///
    /// Zero-width because the reading-line rule is vertical only; the width the
    /// block ships with plays no part in it.
    static func lastBlockFrameAtMaxScroll(
        columnHeight: CGFloat,
        blocksHeight: CGFloat,
        lastBlockHeight: CGFloat,
        lastRowHeight: CGFloat,
        bottomInset: CGFloat = ReaderTopBlockProbe.columnTopInset
    ) -> CGRect {
        CGRect(
            x: 0,
            y: lastBlockTopAtMaxScroll(
                columnHeight: columnHeight,
                blocksHeight: blocksHeight,
                lastBlockHeight: lastBlockHeight,
                lastRowHeight: lastRowHeight,
                bottomInset: bottomInset
            ),
            width: 0,
            height: lastBlockHeight
        )
    }
}
