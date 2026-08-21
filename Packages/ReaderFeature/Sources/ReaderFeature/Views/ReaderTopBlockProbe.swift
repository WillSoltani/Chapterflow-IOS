import SwiftUI
import DesignSystem

/// How the reader's rendered position is turned into a block index.
///
/// The reading column's top reading line is one inset below the top of the
/// column — the same inset the block list pads its content by, so at rest on a
/// freshly opened chapter the line falls inside the first block rather than in
/// the padding above it. The block the line falls in is the block the reader is
/// on.
///
/// This is deliberately a **rendered-geometry** rule and not a scroll-offset or
/// seek-intent rule. `READER-SEEK-DEAD` was exactly the second kind: the app
/// asked a scroll view to move and then believed its own request had not
/// happened, because `.scrollPosition(id:)` never republished. A frame is the
/// result of the layout that actually ran, so it reports a gesture scroll, a
/// programmatic seek and a position restore identically and with no special case.
///
/// ## One layout pass, both frames
///
/// A block asks for its frame in a coordinate space **named on the reading
/// column itself**, so the block's offset below the reading line is resolved in
/// the same layout pass that placed the block. That is what makes the rule exact
/// by construction while the column is *moving*, which is the case that matters
/// most: a reader dismissal carries the column a full screen in about 0.35 s.
///
/// WP-READER-STALL-01 briefly replaced this with two window frames — the block's
/// live frame compared against the column's frame, measured where the column is
/// built and handed down as a stored view property. Two defects came with it and
/// both are why the named space is back:
///
/// - the column frame handed down is always **one update behind** the block
///   frame it is subtracted from, so during a column move the comparison is off
///   by a frame of column travel (about 35 pt at 60 Hz — larger than
///   ``columnTopInset``), and the reports it produces are wrong in *both*
///   directions. `ReaderModel.didScrollToBlock` debounces the durable write, but
///   `onDisappear` flushes it synchronously, and dismissal is exactly when the
///   staleness is largest — so the wrong report is the one that becomes the
///   reader's saved position;
/// - carrying the column frame as a stored property of the block list makes
///   every frame of every column move rebuild the whole (deliberately non-lazy)
///   column. Measured: see docs/PerfBudget.md, `READER-CLOSE-WEDGE`.
///
/// It bought nothing to offset that: the window form was measured **not** to be
/// `READER-SCROLL-STALL` — the stall was unchanged with it in place, and it was
/// the lazy stack's own size estimation, fixed in ``ReaderBlockListView``.
enum ReaderTopBlockProbe {

    /// The distance below the top of the reading column at which the reader's
    /// position is read. Equal to the block list's own top content inset.
    static let columnTopInset: CGFloat = .cfSpacing24

    /// The name of the reading column's coordinate space.
    ///
    /// Held here rather than on `ReaderScrollColumn` so it can be read from the
    /// geometry closure below without crossing an actor boundary.
    static let coordinateSpaceName = "cf.reader.column"

    /// The reading column's own visible bounds: a block frame measured in it has
    /// a `minY` equal to its distance below the top of what the reader can see.
    static var coordinateSpace: NamedCoordinateSpace { .named(coordinateSpaceName) }

    /// Whether a block occupying `frame` (in the reading column's coordinate
    /// space) is the block at the top reading line.
    ///
    /// Blocks are laid out contiguously with no spacing, so at most one block
    /// satisfies this at any moment. When the column is over-scrolled past its
    /// own top no block does, and nothing is reported — a rubber-band must not
    /// rewind a reader's measured position.
    static func isAtTopReadingLine(_ frame: CGRect) -> Bool {
        frame.minY <= columnTopInset && frame.maxY > columnTopInset
    }
}

extension View {
    /// Reports `index` through `report` whenever this block comes to occupy the
    /// reading column's top reading line.
    ///
    /// A no-op when `report` is nil, which is also what keeps lists rendered
    /// outside the reading column (previews, `ReaderContentView`, a paginated
    /// page) from measuring against a coordinate space that is not there.
    @ViewBuilder
    func reportsTopBlock(index: Int, report: ((Int) -> Void)?) -> some View {
        if let report {
            onGeometryChange(for: Bool.self) { proxy in
                ReaderTopBlockProbe.isAtTopReadingLine(
                    proxy.frame(in: ReaderTopBlockProbe.coordinateSpace)
                )
            } action: { isAtTop in
                if isAtTop { report(index) }
            }
        } else {
            self
        }
    }
}
