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
/// ## Why both frames, and why the window
///
/// A block and the column it scrolls in are compared in the **window's** space,
/// with the column's own frame measured where the column is built and handed
/// down — the same shape ``ReaderVisiblePageProbe`` had to adopt for the pager.
/// Written the other way, each block asked for its frame in a coordinate space
/// *named on the scroll view it is inside*, so the per-block hot path of every
/// scroll depended on the geometry of the very container whose content was being
/// sized. The window does not depend on what the column is doing.
///
/// Honest about what that bought: this was tried as the fix for
/// `READER-SCROLL-STALL` and measured **not** to be it — the stall was
/// unchanged with it in place (docs/PerfBudget.md). It is kept because the
/// dependency is real and worth not having, and because the column frame it
/// introduces is what ``ReaderBlockListView``'s end-of-chapter gutter is sized
/// from. The stall itself was the lazy stack's size estimation, fixed there.
enum ReaderTopBlockProbe {

    /// The distance below the top of the reading column at which the reader's
    /// position is read. Equal to the block list's own top content inset.
    static let columnTopInset: CGFloat = .cfSpacing24

    /// Whether a block occupying `frame` — measured **relative to the reading
    /// column's visible top** — is the block at the top reading line.
    ///
    /// Blocks are laid out contiguously with no spacing, so at most one block
    /// satisfies this at any moment. When the column is over-scrolled past its
    /// own top no block does, and nothing is reported — a rubber-band must not
    /// rewind a reader's measured position.
    static func isAtTopReadingLine(_ frame: CGRect) -> Bool {
        frame.minY <= columnTopInset && frame.maxY > columnTopInset
    }

    /// The same rule, for a block and a column both measured in the window.
    ///
    /// A column with no height has not been laid out yet, and "not measured" is
    /// not "the top of the chapter" (AGENTS §15), so nothing is reported until
    /// the column has a frame to be measured against.
    static func isAtTopReadingLine(_ block: CGRect, inColumn column: CGRect) -> Bool {
        guard column.height > 0 else { return false }
        return isAtTopReadingLine(block.offsetBy(dx: -column.minX, dy: -column.minY))
    }
}

extension View {
    /// Reports `index` through `report` whenever this block comes to occupy the
    /// reading line of `column` (a frame in the window's coordinate space).
    ///
    /// A no-op when `report` is nil, which is also what keeps lists rendered
    /// outside the reading column (previews, `ReaderContentView`, a paginated
    /// page) from reporting a position nothing is listening for.
    @ViewBuilder
    func reportsTopBlock(index: Int, inColumn column: CGRect, report: ((Int) -> Void)?) -> some View {
        if let report {
            onGeometryChange(for: Bool.self) { proxy in
                ReaderTopBlockProbe.isAtTopReadingLine(proxy.frame(in: .global), inColumn: column)
            } action: { isAtTop in
                if isAtTop { report(index) }
            }
        } else {
            self
        }
    }
}
