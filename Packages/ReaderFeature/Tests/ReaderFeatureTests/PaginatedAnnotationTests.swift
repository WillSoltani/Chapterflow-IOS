import SwiftUI
import Testing
import Foundation
import Models
import Persistence
@testable import ReaderFeature

// CL-013 — paginated reading built every page as
// `ReaderBlockListView(blocks: pageBlocks(index), appearance: appearance)`: no
// annotation model, no wash source, and rows numbered from zero on every page.
// Highlights, notes and the long-press menu vanished the moment a reader chose
// pages, and a highlight made on page 2 would have been filed against a block on
// page 1.
//
// These tests read the page the reader is actually shown, the way
// `ReaderViewMountingTests` reads the reader: a Mirror walk over the built view
// values. `ReaderPaginatedView` itself is iOS-only (`TabView(.page)`), so the
// pages are read through ``ReaderControlSurface/paginatedContent(appearance:)``,
// which builds every page on every platform and is the only thing the pager
// renders (`content.blockList(onPage:)`). The iOS-only test at the end checks the
// mounted pager carries exactly that content.

@MainActor
@Suite("Paginated annotations and wash (CL-013)")
struct PaginatedAnnotationTests {

    // MARK: - Helpers

    private func makeModel(_ name: String) throws -> ReaderControlsModel {
        let key = "test.paginated.annotations.\(name)"
        let defaults = try #require(UserDefaults(suiteName: key))
        defaults.removePersistentDomain(forName: key)
        let model = ReaderControlsModel(
            chapter: previewChapterRaw,
            bookId: "b-atomic-habits",
            variantFamily: .emh,
            preferences: AppPreferences(defaults: defaults),
            store: KeyValueStore(defaults: defaults)
        )
        model.readingMode = .paginate
        return model
    }

    private func makeAnnotations(for model: ReaderControlsModel) -> AnnotationModel {
        AnnotationModel(
            bookId: "b-atomic-habits",
            chapterId: model.resolvedChapter.chapterId,
            variantKey: model.selectedVariant.rawValue,
            toneKey: model.selectedTone.rawValue,
            repository: FakeAnnotationRepository()
        )
    }

    /// The `blockIndex` of the first `AnnotatedBlock` in `value`'s reflected
    /// tree. `AnnotatedBlock` is generic over its content, which is an opaque
    /// type, so it is found by name and read by label.
    private func annotatedBlockIndex(in value: Any, depth: Int = 0) -> Int? {
        if String(describing: type(of: value)).hasPrefix("AnnotatedBlock<") {
            return Mirror(reflecting: value).children.first { $0.label == "blockIndex" }?.value as? Int
        }
        guard depth < 32 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let found = annotatedBlockIndex(in: child.value, depth: depth + 1) { return found }
        }
        return nil
    }

    private func firstView<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let match = value as? T { return match }
        guard depth < 32 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let match = firstView(type, in: child.value, depth: depth + 1) { return match }
        }
        return nil
    }

    /// The wash layer a row of `list` really builds.
    private func washLayer(_ list: ReaderBlockListView, row: Int) -> CitationWashLayer? {
        firstView(CitationWashLayer.self, in: list.row(index: row))
    }

    /// The scrolling column's block list, as the surface builds it in scroll mode.
    private func scrollList(_ surface: ReaderControlSurface) throws -> ReaderBlockListView {
        let column = try #require(firstView(ReaderScrollColumn.self, in: surface.body), "scroll mode mounts no column")
        let content = ReaderScrollColumnContent(
            model: column.model,
            appearance: column.appearance,
            annotationModel: column.annotationModel,
            reportTopBlock: column.reportTopBlock,
            carryColumn: { _ in }
        )
        return try #require(firstView(ReaderBlockListView.self, in: content.body), "the column builds no block list")
    }

    // MARK: - F

    @Test("every page wraps its blocks in AnnotatedBlock with chapter-absolute indices, and a highlight is found in both modes")
    func everyPageWrapsBlocksWithChapterAbsoluteIndices() async throws {
        let model = try makeModel("F")
        let annotations = makeAnnotations(for: model)
        let surface = ReaderControlSurface(model: model, annotationModel: annotations)
        let pages = surface.paginatedContent(appearance: .default)
        try #require(model.pagination.pageCount > 2, "the fixture must have a page 2 and beyond")

        for page in 0..<model.pagination.pageCount {
            let range = model.pagination.blockIndices(onPage: page)
            let list = pages.blockList(onPage: page)
            #expect(list.blocks.count == range.count)
            for row in list.blocks.indices where !list.blocks[row].plainText.isEmpty {
                #expect(
                    annotatedBlockIndex(in: list.row(index: row)) == range.lowerBound + row,
                    "page \(page) row \(row) is not wrapped by AnnotatedBlock at chapter index \(range.lowerBound + row)"
                )
            }
        }

        // A highlight made on page 2's first block, as its long-press menu makes it.
        let pageTwo = model.pagination.blockIndices(onPage: 1)
        let pageTwoList = pages.blockList(onPage: 1)
        let firstOnPageTwo = try #require(annotatedBlockIndex(in: pageTwoList.row(index: 0)))
        #expect(firstOnPageTwo == pageTwo.lowerBound)
        let block = model.blocks[firstOnPageTwo]
        annotations.createHighlight(
            blockIndex: firstOnPageTwo, blockText: block.plainText, blockType: block.typeName, color: .yellow
        )
        await waitUntil(timeout: .seconds(5)) { !annotations.activeHighlights(forBlock: pageTwo.lowerBound).isEmpty }

        // Scroll mode finds it on the same block.
        model.readingMode = .scroll
        let column = try scrollList(surface)
        let scrollIndex = try #require(
            annotatedBlockIndex(in: column.row(index: pageTwo.lowerBound)),
            "scroll mode does not wrap the highlighted block"
        )
        #expect(scrollIndex == firstOnPageTwo, "the two modes file the same block under different indices")
        #expect(!annotations.activeHighlights(forBlock: scrollIndex).isEmpty)

        // And a highlight made in scroll mode shows on its page.
        let lastPage = model.pagination.pageCount - 1
        let lastRange = model.pagination.blockIndices(onPage: lastPage)
        let target = lastRange.lowerBound
        annotations.createHighlight(
            blockIndex: target, blockText: model.blocks[target].plainText,
            blockType: model.blocks[target].typeName, color: .blue
        )
        await waitUntil(timeout: .seconds(5)) { !annotations.activeHighlights(forBlock: target).isEmpty }
        model.readingMode = .paginate
        let pagedIndex = annotatedBlockIndex(in: pages.blockList(onPage: lastPage).row(index: 0))
        #expect(pagedIndex == target, "a highlight made while scrolling is not on its block in pages")
    }

    // MARK: - G

    @Test("a citation wash paints the landed block in pages, under the measured-landing rule")
    func citationWashPaintsTheLandedBlockInPages() throws {
        let model = try makeModel("G")
        let surface = ReaderControlSurface(model: model, annotationModel: makeAnnotations(for: model))
        let lastPage = model.pagination.pageCount - 1
        let range = model.pagination.blockIndices(onPage: lastPage)
        try #require(range.lowerBound > ReaderCitationJump.paragraphTolerance, "the cited block must be a carry away")
        try #require(range.count > 1, "the landing page needs a second block to stay dry")

        // A citation of the last page's first block, from the top of the chapter:
        // the jump turns the page, and the page the reader can see reports.
        model.jumpToCitation(blockIndex: range.lowerBound)
        #expect(model.citationWash.blockIndex == nil, "a wash armed on request, before any landing")
        surface.seekPaginatedReadingToPendingAnchor()
        #expect(model.selectedPage == lastPage)
        surface.reportPageOnScreen(lastPage)
        #expect(model.citationWash.blockIndex == range.lowerBound)

        let list = surface.paginatedContent(appearance: .default).blockList(onPage: lastPage)
        let landed = try #require(washLayer(list, row: 0), "the page builds no wash layer")
        #expect(landed.index == range.lowerBound)
        #expect(landed.source.washes(blockIndex: landed.index), "the landed block on the page is not washed")
        let next = try #require(washLayer(list, row: 1))
        #expect(!next.source.washes(blockIndex: next.index), "a block the reader did not land on is washed")

        // Every other page stays dry.
        for page in 0..<lastPage {
            let other = surface.paginatedContent(appearance: .default).blockList(onPage: page)
            for row in other.blocks.indices {
                let layer = try #require(washLayer(other, row: row))
                #expect(!layer.source.washes(blockIndex: layer.index), "page \(page) row \(row) is washed")
            }
        }
    }

#if os(iOS)
    @Test("the mounted pager renders the surface's page content")
    func mountedPagerCarriesTheAnnotatedContent() throws {
        let model = try makeModel("mounted")
        let annotations = makeAnnotations(for: model)
        let surface = ReaderControlSurface(model: model, annotationModel: annotations)
        let pager = try #require(firstView(ReaderPaginatedView.self, in: surface.body))
        let range = model.pagination.blockIndices(onPage: 1)
        #expect(annotatedBlockIndex(in: pager.content.blockList(onPage: 1).row(index: 0)) == range.lowerBound)
    }
#endif
}
