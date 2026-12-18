import SwiftUI
import Models
import DesignSystem

/// What every page of paginated reading is built from, and the one place a page
/// is turned into a block list (CL-013).
///
/// A page is the same reading as the scrolling column, cut at the chapter's
/// headings, so it gets what the column gets: the annotation model (highlight
/// tint, note badge, the long-press menu and "My Highlights" via
/// `AnnotatedBlock`), the cross-variant switch, and the **live** citation wash
/// source. Its rows are numbered from
/// `pagination.blockIndices(onPage:).lowerBound`, so every index a page hands
/// to annotation, anchor, wash and position code is the chapter's own: a
/// highlight made on page 2 is the highlight scroll mode shows on that block.
///
/// Compiled on every platform, unlike the pager, so the macOS `swift test` lane
/// can build the page a reader is shown and read what it wraps.
@MainActor
struct ReaderPageContent {
    let blocks: [ReaderBlock]
    let pagination: ReaderPagination
    let appearance: ReadingAppearance
    var annotationModel: AnnotationModel?
    var switchToVariantTone: ((String, String) -> Void)?
    var wash: ReaderCitationWashSource = .fixed(nil)

    /// The block list for `page`, numbered in chapter blocks.
    func blockList(onPage page: Int) -> ReaderBlockListView {
        let range = pagination.blockIndices(onPage: page)
        let fits = range.lowerBound >= 0 && range.upperBound <= blocks.count
        return ReaderBlockListView(
            blocks: fits ? Array(blocks[range]) : [],
            appearance: appearance,
            annotationModel: annotationModel,
            switchToVariantTone: switchToVariantTone,
            wash: wash,
            startIndex: range.lowerBound
        )
    }
}

#if os(iOS)

/// A page-based reading view where each page contains one chapter section.
///
/// Sections are delimited by `ReaderBlock.heading` entries. Swipe left or
/// right to advance through pages — same content as the scroll view, arranged
/// for a focused, page-at-a-time reading experience.
///
/// **Paging is reading, so paging reports a position.** Turning a page is the
/// reader moving through the chapter, and before this view could say which block
/// a page starts on, a reader could page through a whole chapter while the
/// product recorded that they never left the first one
/// (`READER-PAGEMODE-POSITION-DEAD`).
///
/// It reports through two writes, and both of them are measurements of a page
/// that is already on screen:
///
/// - **A swipe** is `TabView` writing ``currentPage`` after the turn, and the
///   binding it is handed (`ReaderControlSurface.pageSelection`) reports the
///   block that page starts on.
/// - **Any page on screen**, however it got there, is measured from its own
///   rendered frame (``ReaderVisiblePageProbe``) and reported through
///   ``reportPageOnScreen``. This is what carries a *seek*: the app writes the
///   selection itself and `TabView` never writes it back, so without a rendered
///   signal the only thing left to report would be the page the seek asked for —
///   a position the reader may not be at.
///
/// Nothing here decides what a page *means* in blocks: ``ReaderPagination`` is
/// the one map, read by this view for its content and by the control surface for
/// the position, so a page and a block index can never name two different places.
public struct ReaderPaginatedView: View {
    /// Everything a page is built from. Internal so a test can build the page the
    /// mounted pager would and read what it wraps.
    let content: ReaderPageContent
    private var pagination: ReaderPagination { content.pagination }
    private var appearance: ReadingAppearance { content.appearance }

    /// The page the pager is selected on.
    ///
    /// Internal rather than private so a test can drive the same write a swipe
    /// makes — `TabView` writing its selection — and prove the reader's measured
    /// position follows it, without a simulator.
    @Binding var currentPage: Int

    /// The page measured to be in front of the reader, or `nil` before the
    /// pager has laid out. Drives the page indicator, which therefore shows a
    /// page the reader is on rather than one the pager was asked for.
    @State private var pageOnScreen: Int?

    /// The pager's own frame in the window, handed down to each page so it can
    /// tell whether it is the one in front of the reader.
    @State private var pagerFrame: CGRect = .zero

    /// Where the page the reader can actually see is reported.
    ///
    /// Held as a stored property rather than built inline so a test can prove
    /// the pager really is wired to the reader's position sink instead of merely
    /// rendering.
    let reportPageOnScreen: (Int) -> Void

    init(
        content: ReaderPageContent,
        currentPage: Binding<Int>,
        reportPageOnScreen: @escaping (Int) -> Void
    ) {
        self.content = content
        self._currentPage = currentPage
        self.reportPageOnScreen = reportPageOnScreen
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $currentPage) {
                ForEach(0..<pagination.pageCount, id: \.self) { index in
                    ScrollView {
                        content.blockList(onPage: index)
                    }
                    .background(appearance.colors.pageBg)
                    .reportsVisiblePage(index: index, inPager: pagerFrame) { page in
                        pageOnScreen = page
                        reportPageOnScreen(page)
                    }
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // The pager's own frame, measured where the pager is built. Each
            // page is hosted separately by `TabView(.page)` and cannot see a
            // coordinate space named here, so the window is the one space the
            // two can be compared in.
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                pagerFrame = frame
            }
            .background(appearance.colors.pageBg)

            if pagination.pageCount > 1, let pageOnScreen {
                pageIndicator(pageOnScreen)
            }
        }
        .readerAppearance(appearance)
    }

    // MARK: - Page indicator

    /// Which page the reader is on, shown for the page that is **measured** to
    /// be in front of them rather than the one the pager was last asked for.
    ///
    /// It is therefore absent until the first page has been measured — a beat,
    /// on the first layout — because "not measured yet" is not "page one"
    /// (AGENTS §15). Reading a selection the pager may not have adopted would
    /// make the dots the only thing on the screen still willing to state a
    /// position nothing confirmed.
    ///
    /// It is one accessibility element rather than a row of unlabelled circles,
    /// so VoiceOver announces "Page 2 of 3" instead of skipping the reader's
    /// only indication of where they are in the chapter.
    private func pageIndicator(_ page: Int) -> some View {
        HStack(spacing: .cfSpacing4) {
            ForEach(0..<pagination.pageCount, id: \.self) { index in
                Circle()
                    .fill(index == page ? Color.cfAccent : Color.cfSeparator)
                    .frame(
                        width: index == page ? 7 : 5,
                        height: index == page ? 7 : 5
                    )
                    .animation(.spring(duration: 0.2), value: page)
            }
        }
        .padding(.vertical, .cfSpacing8)
        .padding(.horizontal, .cfSpacing16)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, .cfSpacing32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(page + 1) of \(pagination.pageCount)")
        .accessibilityValue("\(page + 1)")
    }
}
#endif
