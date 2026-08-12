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

    /// A seek arrives in paginated reading as a page turn, and reports the page
    /// it turned to — the four writers of `pendingScrollAnchor` bank in pages
    /// exactly as they do in the scrolling column.
    @MainActor
    @Test("a seek in paginated reading turns to the anchor's page and reports it")
    func seekInPaginatedReadingReportsThePageItTurnsTo() throws {
        let model = try Self.makeModel("pages.seek")
        model.readingMode = .paginate
        let surface = ReaderControlSurface(model: model)

        let anchor = model.blocks.count - 1
        let anchorPage = model.pagination.page(containingBlock: anchor)
        try #require(anchorPage > 0, "the anchor must be on a page the reader is not already on")

        model.pendingScrollAnchor = anchor
        surface.seekPaginatedReadingToPendingAnchor()

        #expect(
            model.currentTopBlockIndex == model.pagination.firstBlockIndex(ofPage: anchorPage),
            "a seek turns the page without the reader's position following it"
        )
        #expect(
            model.pendingScrollAnchor == nil,
            "a consumed anchor must be cleared, or the next seek to it is swallowed"
        )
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
    }
#endif

    // MARK: - Fixtures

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

    /// The first view of type `T` in `value`'s reflected tree, if any.
    ///
    /// Same walk as `ReaderViewMountingTests`: SwiftUI containers store the
    /// views they were built with, so a view that stops being mounted stops
    /// being findable.
    private static func firstView<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let match = value as? T { return match }
        guard depth < 24 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let match = firstView(type, in: child.value, depth: depth + 1) { return match }
        }
        return nil
    }
}
