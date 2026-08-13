import SwiftUI

/// How paginated reading's rendered position is turned into a page index.
///
/// The scrolling column measures the block that came to rest on its top reading
/// line (``ReaderTopBlockProbe``). Paginated reading has the same problem one
/// axis over: which page is *on screen*, as opposed to which page the app last
/// asked the pager to show.
///
/// The distinction is the whole point. A swipe is `TabView` writing its own
/// selection after the turn, so that write is a measurement. A **seek** is the
/// app writing the selection itself, and nothing in SwiftUI promises the pager
/// adopts it — a selection written in the same update the pager is first built,
/// or written while a swipe is in flight, can be ignored. Reporting the seek's
/// own page would then publish a position the reader is not at, which is the
/// mistake ``ReaderControlsModel/reportVisibleTopBlock(_:)`` exists to refuse
/// (AGENTS §3: never store a value the app has not measured). So the page a seek
/// asks for is only ever a request; what is reported is the page whose rendered
/// frame is actually in front of the reader.
///
/// ## Why both frames, and why the window
///
/// `TabView(.page)` hosts each page separately, so a coordinate space named on
/// the pager is **not** resolvable from inside a page — measured: with the rule
/// written that way the pager reported no page at all, and the journey that
/// requires the reader to name the page on screen failed at 20 s. The window is
/// the one space both the pager and its pages can be measured in, so the pager's
/// own frame is measured where the pager is built and handed down to be compared
/// against.
enum ReaderVisiblePageProbe {

    /// Whether a page occupying `page` is the page in front of the reader, given
    /// the pager occupying `pager`. Both frames are in the window's space.
    ///
    /// The reading position is the middle of the pager: pages are laid out
    /// contiguously and each one is as wide as the pager, so at any moment — at
    /// rest or half way through a swipe — exactly one page covers that line. A
    /// page that covers it is the page being read; a page that does not is
    /// either behind or still coming.
    ///
    /// A pager or a page with no width has not been laid out yet, and "not
    /// measured" is not "page one" (AGENTS §15), so nothing is reported.
    static func isPageOnScreen(_ page: CGRect, inPager pager: CGRect) -> Bool {
        guard pager.width > 0, page.width > 0 else { return false }
        let readingLine = pager.midX
        return page.minX <= readingLine && page.maxX > readingLine
    }
}

extension View {
    /// Reports `index` through `report` whenever this page comes to be the page
    /// on screen inside `pager` (a frame in the window's coordinate space).
    ///
    /// A no-op when `report` is nil, which keeps a page rendered outside a pager
    /// (a preview) from reporting a position nothing is listening for.
    @ViewBuilder
    func reportsVisiblePage(index: Int, inPager pager: CGRect, report: ((Int) -> Void)?) -> some View {
        if let report {
            onGeometryChange(for: Bool.self) { proxy in
                ReaderVisiblePageProbe.isPageOnScreen(proxy.frame(in: .global), inPager: pager)
            } action: { isOnScreen in
                if isOnScreen { report(index) }
            }
        } else {
            self
        }
    }
}
