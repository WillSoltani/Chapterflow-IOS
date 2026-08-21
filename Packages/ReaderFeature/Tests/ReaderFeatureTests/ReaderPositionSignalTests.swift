import SwiftUI
import Testing
import Foundation
import Models
import Persistence
@testable import ReaderFeature

// MARK: - The reader's position signal

/// WP-READER-SEEK-01 — the reader's measured position, and the one path it
/// travels.
///
/// The defect these pin (`READER-SEEK-DEAD`, `READER-PAGEMODE-POSITION-DEAD`)
/// was only ever visible from a simulator: `currentTopBlockIndex` was written in
/// exactly one place, `.onChange(of: scrollPositionID)` in the scrolling
/// content, and a programmatic `scrollTo` does not republish that binding — so
/// every seek in the app moved the reader while the read percentage, the banked
/// reading time and the durable position stayed where the chapter opened, and
/// paging through a chapter reported nothing at all.
///
/// These are the fast half of the proof: the geometry rule that decides where
/// the reader is, the page-to-block map paginated reading now reports through,
/// the sink both of them write to, and — by reading the view tree the reader
/// actually builds — that the scrolling column is handed a sink that reaches the
/// model rather than one that goes nowhere. The journeys in
/// `ChapterFlowUITests/Journeys/ReaderPositionPathsJourneyTests.swift` are the
/// end-to-end half.
@Suite("Reader position signal")
struct ReaderPositionSignalTests {

    // MARK: - Where the reader is, measured from rendered frames

    /// The geometry at rest on a freshly opened chapter: the block list's own
    /// top inset puts the first block's top edge exactly on the reading line.
    @Test("the block a chapter opens on is the block at the top reading line")
    func openingBlockIsMeasuredAsTop() {
        let opening = CGRect(x: 0, y: ReaderTopBlockProbe.columnTopInset, width: 402, height: 120)
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(opening))
    }

    /// The geometry WP-JOURNEY-01 measured after the highlights list's
    /// jump-to-note: the noted block came to rest 8 pt below the column's top,
    /// leaving a sliver of the block above it still on screen.
    ///
    /// This is the case the whole defect turns on. A rule that answered "the
    /// topmost visible block" would still name the block the chapter opened on,
    /// the read percentage would not move, and the jump would go on banking
    /// nothing — which is exactly what the app did.
    @Test("a seek that leaves a sliver of the previous block still reports the block seeked to")
    func seekedBlockIsMeasuredAsTopDespiteTheSliverAboveIt() {
        let sliverOfPreviousBlock = CGRect(x: 0, y: -32, width: 402, height: 40)
        let seekedTo = CGRect(x: 0, y: 8, width: 402, height: 96)

        #expect(sliverOfPreviousBlock.maxY == seekedTo.minY, "blocks are laid out contiguously")
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(sliverOfPreviousBlock) == false)
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(seekedTo))
    }

    @Test("a block a seek lands exactly at the top of the column is the block at the reading line")
    func blockLandedExactlyAtTheTopIsMeasuredAsTop() {
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(CGRect(x: 0, y: 0, width: 402, height: 80)))
    }

    @Test("a block below the reading line is not reported")
    func blockBelowTheLineIsNotTop() {
        let below = CGRect(
            x: 0,
            y: ReaderTopBlockProbe.columnTopInset + 1,
            width: 402,
            height: 200
        )
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(below) == false)
    }

    /// Rubber-banding past the top of a chapter must not rewind a position:
    /// while the column is over-scrolled no block covers the reading line, so
    /// nothing is reported and the last measured position stands.
    @Test("an over-scrolled column reports no block at all")
    func overScrolledColumnReportsNothing() {
        let pulledDown = CGRect(x: 0, y: 96, width: 402, height: 120)
        #expect(ReaderTopBlockProbe.isAtTopReadingLine(pulledDown) == false)
    }

    /// Exactly one block covers the reading line at any moment — the property
    /// that lets each block decide for itself, with no collector to go stale.
    @Test("contiguous blocks name exactly one block at the reading line")
    func exactlyOneBlockIsAtTheReadingLine() {
        let heights: [CGFloat] = [120, 64, 200, 48, 90]
        for scroll in stride(from: 0.0 as CGFloat, through: 480, by: 7) {
            var y = ReaderTopBlockProbe.columnTopInset - scroll
            var atLine = 0
            for height in heights {
                if ReaderTopBlockProbe.isAtTopReadingLine(
                    CGRect(x: 0, y: y, width: 402, height: height)
                ) {
                    atLine += 1
                }
                y += height
            }
            #expect(atLine <= 1, "two blocks claimed the reading line at scroll \(scroll)")
        }
    }

    // MARK: - Which page the reader can see, measured from rendered frames

    /// The pager at rest: the page filling the pager is the page being read.
    /// Both frames are in the window, where the reader's chapter sits below the
    /// progress bar rather than at the origin.
    @Test("the page filling the pager is the page on screen")
    func settledPageIsOnScreen() {
        #expect(ReaderVisiblePageProbe.isPageOnScreen(Self.page(0), inPager: Self.pager))
    }

    /// The case the paginated half of this defect turns on. A seek writes the
    /// pager's selection and `TabView` never writes it back — and is not obliged
    /// to adopt it. If the pager stayed where it was, the page the seek asked for
    /// is still off to the right, and nothing about it may be reported.
    @Test("a page the pager has not brought on screen is not reported")
    func unadoptedPageIsNotOnScreen() {
        #expect(ReaderVisiblePageProbe.isPageOnScreen(Self.page(1), inPager: Self.pager) == false)
        #expect(ReaderVisiblePageProbe.isPageOnScreen(Self.page(-1), inPager: Self.pager) == false)
    }

    /// Exactly one page covers the reading line at every point of a swipe — the
    /// property that lets each page decide for itself, with no collector to go
    /// stale and no moment where two pages both claim the reader.
    @Test("contiguous pages name exactly one page on screen, at every point of a swipe")
    func exactlyOnePageIsOnScreen() {
        let width = Self.pager.width
        for swipe in stride(from: 0.0 as CGFloat, through: 3 * width, by: 6.5) {
            var onScreen = 0
            for page in 0..<4 {
                let frame = Self.page(CGFloat(page)).offsetBy(dx: -swipe, dy: 0)
                if ReaderVisiblePageProbe.isPageOnScreen(frame, inPager: Self.pager) { onScreen += 1 }
            }
            #expect(onScreen == 1, "\(onScreen) pages claimed the reader at swipe offset \(swipe)")
        }
    }

    /// A pager or a page with no width has not been laid out, so there is no
    /// page on screen to report. "Not measured yet" is not "page one"
    /// (AGENTS §15) — and this is the case that decides what happens when the
    /// geometry cannot be resolved at all: nothing is claimed.
    @Test("a pager that has not been laid out reports no page")
    func unlaidOutPagerReportsNothing() {
        #expect(ReaderVisiblePageProbe.isPageOnScreen(Self.page(0), inPager: .zero) == false)
        #expect(ReaderVisiblePageProbe.isPageOnScreen(.zero, inPager: Self.pager) == false)
    }

    // MARK: - Pages map back to blocks

    @Test("every page reports the block it starts on, and every block maps back to its page")
    func pageAndBlockRoundTrip() {
        let blocks = Self.sectionedBlocks
        let pagination = ReaderPagination(blocks: blocks)

        #expect(pagination.pageCount == 3)
        #expect(pagination.firstBlockIndices == [0, 2, 5])

        for page in 0..<pagination.pageCount {
            for block in pagination.blockIndices(onPage: page) {
                #expect(
                    pagination.page(containingBlock: block) == page,
                    "block \(block) must map back to page \(page)"
                )
            }
        }
    }

    @Test("turning a page reports a block the previous page did not")
    func turningAPageMovesTheBlockIndex() {
        let pagination = ReaderPagination(blocks: Self.sectionedBlocks)
        let first = pagination.firstBlockIndex(ofPage: 0)
        let second = pagination.firstBlockIndex(ofPage: 1)
        #expect(second > first)
    }

    @Test("a page index outside the chapter clamps instead of trapping")
    func outOfRangePagesClamp() {
        let pagination = ReaderPagination(blocks: Self.sectionedBlocks)
        #expect(pagination.firstBlockIndex(ofPage: -4) == 0)
        #expect(pagination.firstBlockIndex(ofPage: 99) == 5)
        #expect(pagination.blockIndices(onPage: 99).upperBound == Self.sectionedBlocks.count)
    }

    @Test("an empty chapter is one empty page, not a crash")
    func emptyChapterPaginates() {
        let pagination = ReaderPagination(blocks: [])
        #expect(pagination.pageCount == 1)
        #expect(pagination.firstBlockIndex(ofPage: 0) == 0)
        #expect(pagination.blockIndices(onPage: 0).isEmpty)
    }

    // MARK: - The sink

    @MainActor
    @Test("a measured position moves the read percentage")
    func reportedPositionMovesTheReadPercentage() throws {
        let model = try Self.makeModel("sink.moves")
        let opening = model.readPercent

        model.reportVisibleTopBlock(model.blocks.count - 1)

        #expect(model.currentTopBlockIndex == model.blocks.count - 1)
        #expect(model.readPercent > opening)
        #expect(model.readPercent == 1.0)
    }

    @MainActor
    @Test("a position outside the chapter is clamped, never stored as given")
    func reportedPositionIsClamped() throws {
        let model = try Self.makeModel("sink.clamps")

        model.reportVisibleTopBlock(9_999)
        #expect(model.currentTopBlockIndex == model.blocks.count - 1)

        model.reportVisibleTopBlock(-3)
        #expect(model.currentTopBlockIndex == 0)
    }

    @MainActor
    @Test("a rebuilt chapter cannot leave the position pointing past the end")
    func rebuildClampsTheMeasuredPosition() throws {
        let model = try Self.makeModel("sink.rebuild")
        model.reportVisibleTopBlock(model.blocks.count - 1)
        let before = model.currentTopBlockIndex

        // `hard` is the fixture's largest variant and `easy` its smallest, so
        // this rebuild really does shrink the block array under the position.
        model.switchVariant(.hard, currentTopIndex: before)
        model.switchVariant(.easy, currentTopIndex: model.currentTopBlockIndex)

        #expect(model.currentTopBlockIndex <= model.blocks.count - 1)
        #expect(model.readPercent <= 1.0)
        #expect(model.pagination.pageCount >= 1)
    }

    // MARK: - The wiring

    /// The scrolling column the reader actually builds is handed a sink that
    /// reaches the model.
    ///
    /// Deleting the `reportTopBlock:` argument, or handing the column a closure
    /// that goes nowhere, turns this red — which is the regression that shipped:
    /// the column rendered perfectly and reported nothing.
    @MainActor
    @Test("the reading column is wired to the reader's position sink")
    func scrollColumnIsWiredToTheSink() throws {
        let model = try Self.makeModel("wiring.scroll")
        let surface = ReaderControlSurface(model: model)

        let column = try #require(
            Self.firstView(ReaderScrollColumn.self, in: surface.body),
            "the reader's scrolling column is not mounted by ReaderControlSurface"
        )

        column.reportTopBlock(3)
        #expect(
            model.currentTopBlockIndex == 3,
            "the scrolling column measures a position that never reaches the model"
        )
    }

    /// Turning a page — the write a swipe makes — moves the reader's measured
    /// position to the block that page starts on.
    ///
    /// Driven through `pageSelection`, the binding paginated reading is handed
    /// and `TabView` writes, so this is the production path rather than a call
    /// to the sink placed next to it. Take the report out of that setter and
    /// this is red, which is the regression that shipped: pages turned, the
    /// chapter went by, and the product recorded that the reader never left the
    /// block it opened on (`READER-PAGEMODE-POSITION-DEAD`).
    @MainActor
    @Test("turning a page moves the reader's measured position")
    func turningAPageReportsThePageItLandsOn() throws {
        let model = try Self.makeModel("pages.turn")
        model.readingMode = .paginate
        let surface = ReaderControlSurface(model: model)
        try #require(model.pagination.pageCount > 1, "the fixture must have a page to turn to")

        surface.pageSelection.wrappedValue = 1

        #expect(
            model.currentTopBlockIndex == model.pagination.firstBlockIndex(ofPage: 1),
            "turning a page measures a position that never reaches the model"
        )
        #expect(model.readPercent > 0)
    }

    /// A seek arrives in paginated reading as a page turn — an *ask*, and only an
    /// ask. The four writers of `pendingScrollAnchor` bank in pages exactly as
    /// they do in the scrolling column, and by the same rule: the position
    /// follows the page that renders, never the page the seek requested.
    ///
    /// Both halves are asserted here because either one alone is a defect. Drop
    /// the ask and seeking in paginated mode is dead again; publish the ask and
    /// the reader is moved to a page `TabView` may never have adopted — a
    /// selection written in the same update the pager is built, or during a
    /// swipe, can be ignored, and the app would then report a chapter position
    /// off the back of a page turn that did not happen.
    @MainActor
    @Test("a seek in paginated reading asks for the anchor's page and reports the page that renders")
    func seekInPaginatedReadingAsksAndReportsOnlyWhatRenders() throws {
        let model = try Self.makeModel("pages.seek")
        model.readingMode = .paginate
        let surface = ReaderControlSurface(model: model)

        let anchor = model.blocks.count - 1
        let anchorPage = model.pagination.page(containingBlock: anchor)
        try #require(anchorPage > 0, "the anchor must be on a page the reader is not already on")
        let openedAt = model.currentTopBlockIndex

        model.pendingScrollAnchor = anchor
        surface.seekPaginatedReadingToPendingAnchor()

        #expect(
            model.selectedPage == anchorPage,
            "a seek must still turn the pager to the anchor's page"
        )
        #expect(
            model.currentTopBlockIndex == openedAt,
            "a seek published its own intent as the reader's position, before any page rendered"
        )
        #expect(
            model.pendingScrollAnchor == nil,
            "a consumed anchor must be cleared, or the next seek to it is swallowed"
        )

        // The pager renders the page it was asked for. *Now* the reader has
        // moved, and the position follows.
        surface.reportPageOnScreen(anchorPage)

        #expect(
            model.currentTopBlockIndex == model.pagination.firstBlockIndex(ofPage: anchorPage),
            "a seek turns the page without the reader's position following it"
        )
    }

    /// The page the reader can see is the page that is reported, whichever way
    /// the pager got there — the signal that carries a seek, because `TabView`
    /// never writes a programmatic selection back.
    @MainActor
    @Test("the page on screen reports the block it starts on")
    func pageOnScreenReportsItsFirstBlock() throws {
        let model = try Self.makeModel("pages.rendered")
        model.readingMode = .paginate
        let surface = ReaderControlSurface(model: model)
        let lastPage = model.pagination.pageCount - 1
        try #require(lastPage > 0, "the fixture must have a page to turn to")

        surface.reportPageOnScreen(lastPage)

        #expect(model.currentTopBlockIndex == model.pagination.firstBlockIndex(ofPage: lastPage))
    }

#if os(iOS)
    /// The paginated view the reader actually builds is handed that reporting
    /// binding, and not a plain one.
    ///
    /// Hand it `$paginatedPage` directly — the state it used to get — and this
    /// is red while every other test in this file stays green: the pager works
    /// perfectly and reports nothing.
    ///
    /// `ReaderPaginatedView` is iOS-only (`TabView(.page)`), so this test is
    /// compiled out of the committed `swift test` lane, which runs the packages
    /// on macOS. It is the two tests above — neither of which touches an
    /// iOS-only type — that gate paginated reading's position on every lane.
    @MainActor
    @Test("paginated reading is wired to the reader's position sink")
    func paginatedViewIsWiredToTheSink() throws {
        let model = try Self.makeModel("wiring.pages")
        model.readingMode = .paginate
        let surface = ReaderControlSurface(model: model)

        let pages = try #require(
            Self.firstView(ReaderPaginatedView.self, in: surface.body),
            "paginated reading is not mounted by ReaderControlSurface"
        )

        pages.$currentPage.wrappedValue = 1
        #expect(
            model.currentTopBlockIndex == model.pagination.firstBlockIndex(ofPage: 1),
            "turning a page measures a position that never reaches the model"
        )

        // And the report the *rendered* page makes — the one a seek depends on,
        // because `TabView` never writes a programmatic selection back. Hand the
        // pager a closure that goes nowhere and this is red while the swipe
        // above stays green.
        let lastPage = model.pagination.pageCount - 1
        try #require(lastPage > 1, "the fixture must have a third page to render")
        pages.reportPageOnScreen(lastPage)
        #expect(
            model.currentTopBlockIndex == model.pagination.firstBlockIndex(ofPage: lastPage),
            "the page paginated reading renders never reaches the model"
        )
    }
#endif

    // MARK: - What the reader screen observes

    /// The reader screen drives the read percentage, the chapter-end flag and
    /// the quiz CTA from the reader's **whole** position — the measured block
    /// *and* how many blocks the chapter currently has.
    ///
    /// Narrow this back to `controlsModel.currentTopBlockIndex` and this is red:
    /// a depth or tone switch rebuilds the chapter under a preserved index, so
    /// the index-only observer never fires, and `ReaderModel.readPercent` —
    /// which the progress bar, the ToC sidebar and the quiz CTA all read — keeps
    /// a fraction of a chapter length that no longer exists, while the scrubber
    /// beside it, derived live, shows the true one.
    ///
    /// The observation lives on ``ReaderProgressHeader`` rather than on
    /// `ReaderView` (WP-READER-STALL-01). Observing it is what makes a view
    /// rebuild on every measured report, and `ReaderView` builds the reading
    /// column; the header is the cheapest view in the reader that has to. The
    /// assertion is unchanged — delete the observation, or narrow it to the
    /// block index, and this is red exactly as before.
    @MainActor
    @Test("the reader screen observes the whole position, not just the block index")
    func readerScreenObservesTheWholePosition() async throws {
        let model = await Self.loadedReader("cf.test.position.whole")
        guard case .loaded(let controls) = model.phase else {
            Issue.record("the reader did not load a chapter to observe")
            return
        }

        let header = ReaderProgressHeader(
            readerModel: model,
            controlsModel: controls,
            appearance: ReadingAppearance(preferences: controls.preferences)
        )
        let observed = try #require(
            Self.firstValue(ReaderPosition.self, in: header.body),
            "the reader observes no whole reading position — a rebuilt chapter cannot move its progress"
        )
        #expect(
            observed == controls.measuredPosition,
            "the reader screen is observing something other than the position it renders"
        )
    }

    /// The screen that builds the reading column must not read the reader's
    /// measured position.
    ///
    /// A view's `body` that reads the position is invalidated by every report —
    /// one per block crossed under a dragging finger — and is rebuilt along with
    /// everything it builds. `ReaderView.loadedView` builds `ReaderControlSurface`,
    /// which builds the chapter's block list, so the whole reading column was
    /// re-created once per block the reader crossed, for as long as they read.
    /// Measured (WP-READER-STALL-01): with the observation moved, the column's
    /// body is built **once** for a whole reading session. It is not what
    /// `READER-SCROLL-STALL` was — that was the lazy stack's own size
    /// estimation, and it is fixed in `ReaderBlockListView` — so this pin is
    /// about waste, not about the stall.
    ///
    /// Move the `onChange(of: controlsModel.measuredPosition)` back onto
    /// `ReaderView` and this is red while the test above stays green — which is
    /// the pair, because the position still has to be observed *somewhere*.
    @MainActor
    @Test("the screen that builds the reading column does not observe the position")
    func readerScreenDoesNotObserveThePositionItBuildsTheColumnFrom() async throws {
        let model = await Self.loadedReader("cf.test.position.column")
        guard case .loaded = model.phase else {
            Issue.record("the reader did not load a chapter to observe")
            return
        }

        #expect(
            Self.firstValue(ReaderPosition.self, in: ReaderView(readerModel: model).body) == nil,
            "ReaderView observes the reader's position, so every block crossed rebuilds the column"
        )
    }

    /// The other half: a depth switch really does move the whole position while
    /// deliberately leaving the block index where it was. This is what the
    /// observation above has to fire on, and what an index-only observer could
    /// not see.
    @MainActor
    @Test("a rebuilt chapter moves the reader's position even when the block index does not")
    func rebuildMovesTheWholePositionUnderAPreservedIndex() throws {
        let model = try Self.makeModel("position.rebuild")

        // `hard` is the fixture's largest variant and `easy` its smallest.
        model.switchVariant(.hard, currentTopIndex: 0)
        model.reportVisibleTopBlock(0)
        let inTheLongVariant = model.measuredPosition

        model.switchVariant(.easy, currentTopIndex: 0)
        let inTheShortVariant = model.measuredPosition

        #expect(
            inTheLongVariant.blockCount != inTheShortVariant.blockCount,
            "the two depths must differ in length or this proves nothing"
        )
        #expect(
            inTheLongVariant.blockIndex == inTheShortVariant.blockIndex,
            "the switch is supposed to preserve the reader's block"
        )
        #expect(
            inTheLongVariant != inTheShortVariant,
            "the same block in a chapter of a different length read as the same position"
        )
        #expect(model.readPercent > 0)
    }

    // MARK: - Fixtures

    /// The reader's pager on an iPhone 17 Pro, in the window: full width, below
    /// the progress bar and the navigation bar.
    private static let pager = CGRect(x: 0, y: 141.3, width: 402, height: 732.7)

    /// The `n`th page of that pager, laid out contiguously beside it. `0` is the
    /// page on screen, `1` the page still to the right, `-1` the page behind.
    private static func page(_ index: CGFloat) -> CGRect {
        pager.offsetBy(dx: index * pager.width, dy: 0)
    }

    /// Three heading-delimited sections: 2, 3 and 3 blocks.
    private static var sectionedBlocks: [ReaderBlock] {
        [
            .heading("Chapter", isChapterTitle: true),
            .paragraph("Opening paragraph."),
            .heading("Key Takeaways"),
            .bullet("One."),
            .bullet("Two."),
            .heading("Recap"),
            .paragraph("Recap paragraph."),
            .paragraph("Closing paragraph."),
        ]
    }

    @MainActor
    private static func makeModel(_ name: String) throws -> ReaderControlsModel {
        let key = "test.readerposition.\(name)"
        let defaults = try #require(UserDefaults(suiteName: key))
        defaults.removePersistentDomain(forName: key)
        let model = ReaderControlsModel(
            chapter: previewChapterRaw,
            bookId: "b-atomic-habits",
            variantFamily: .emh,
            preferences: AppPreferences(defaults: defaults),
            store: KeyValueStore(defaults: defaults)
        )
        #expect(model.blocks.count > 1, "the fixture must have blocks to move between")
        return model
    }

    /// A reader that has finished loading its chapter, for reading the view tree
    /// the screen actually builds. Same construction as `ReaderViewMountingTests`.
    @MainActor
    private static func loadedReader(_ suite: String) async -> ReaderModel {
        let model = ReaderModel(
            bookId: "b-atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: FakeReaderRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            isConnected: { true }
        )
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            if case .loading = model.phase { return false }
            return true
        }
        // The model is being inspected, not lived in: stop the poll so nothing
        // moves under the tree being read.
        model.stopConnectivityWatch()
        return model
    }

    /// The first view of type `T` in `value`'s reflected tree, if any.
    ///
    /// Same walk as `ReaderViewMountingTests`: SwiftUI containers store the
    /// views they were built with, so a view that stops being mounted stops
    /// being findable.
    private static func firstView<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        firstValue(type, in: value, depth: depth)
    }

    /// The first value of type `T` anywhere in `value`'s reflected tree.
    ///
    /// Not only views: a `.onChange(of:)` modifier stores the value it observes,
    /// so a distinctly-typed observed value is findable exactly when the screen
    /// is really observing it. The depth bound keeps a pathological structure
    /// from turning a failed search into a hang — the reader's tree is wide but
    /// shallow, and a modifier chain adds one level per modifier.
    private static func firstValue<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let match = value as? T { return match }
        guard depth < 64 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let match = firstValue(type, in: child.value, depth: depth + 1) { return match }
        }
        return nil
    }
}
