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
