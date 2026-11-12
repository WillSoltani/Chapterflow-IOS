import Foundation
import Testing
import Models
import Persistence
@testable import ReaderFeature

/// Invariant 8 (W6-IPAD-LIBRARY, `IPAD-READER-REFLOW-UNANCHORED`): opening the
/// contents sidebar at regular width narrows the reading column, the chapter
/// re-flows, and before this nothing re-anchored the reader — measured on iPad
/// Pro 11-inch (M5) at base `46ba9f7`, 2 of 2 runs: the position left 9 percent
/// read within 0.5 s. A width change now re-anchors to the block measured
/// before it, through `pendingScrollAnchor`, and the re-flow's crossings are not
/// published as the reader moving. The end-to-end proof is
/// `IPadContextJourneyTests.testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar`.
@MainActor
@Suite("Reader width-change re-anchor (Invariant 8)")
struct ReaderWidthChangeAnchorTests {

    private func makeModel(_ name: String) throws -> ReaderControlsModel {
        let key = "test.reader.width-anchor.\(name)"
        let defaults = try #require(UserDefaults(suiteName: key))
        defaults.removePersistentDomain(forName: key)
        let model = ReaderControlsModel(
            chapter: previewChapterRaw,
            bookId: "b-atomic-habits",
            variantFamily: .emh,
            preferences: AppPreferences(defaults: defaults),
            store: KeyValueStore(defaults: defaults)
        )
        try #require(model.blocks.count >= 6, "the fixture chapter needs blocks to move between")
        return model
    }

    @Test("A width change re-anchors to the block measured before it")
    func reanchorsToTheMeasuredBlock() throws {
        let model = try makeModel("reanchor")
        model.reportVisibleTopBlock(3)
        #expect(model.pendingScrollAnchor == nil)

        model.columnWidthWillChange()

        #expect(model.pendingScrollAnchor == 3)
        #expect(model.widthChangeAnchor == 3)
    }

    @Test("The re-flow's crossings do not move the measured position until the seek has run")
    func reflowIsNotReading() throws {
        let model = try makeModel("reflow")
        model.reportVisibleTopBlock(3)
        let before = model.readPercent
        model.columnWidthWillChange()

        // The narrower column puts a later block under the reading line.
        model.reportVisibleTopBlock(5)
        #expect(model.currentTopBlockIndex == 3)
        #expect(model.readPercent == before)

        // The first seek back has run, but the column may still be re-flowing.
        model.clearPendingAnchor()
        model.reportVisibleTopBlock(5)
        #expect(model.currentTopBlockIndex == 3)
        #expect(model.widthChangeAnchor == 3)

        // Settled: one more seek to the held block, then the hold ends.
        model.columnWidthDidSettle()
        #expect(model.pendingScrollAnchor == 3)
        model.clearPendingAnchor()
        #expect(model.widthChangeAnchor == nil)

        // What crosses the line now is the reader.
        model.reportVisibleTopBlock(4)
        #expect(model.currentTopBlockIndex == 4)
    }

    @Test("Every measured width change re-anchors; the first layout and sub-point noise do not")
    func geometryPath() throws {
        let model = try makeModel("geometry")
        model.reportVisibleTopBlock(4)

        model.columnWidthDidChange(from: 0, to: 834)
        #expect(model.pendingScrollAnchor == nil, "the first measurement is a layout, not a change")
        model.columnWidthDidChange(from: 834, to: 834.2)
        #expect(model.pendingScrollAnchor == nil)

        model.columnWidthDidChange(from: 834, to: 534)
        #expect(model.pendingScrollAnchor == 4)
        #expect(model.widthChangeAnchor == 4)

        // The animation's further widths keep the block held first.
        model.reportVisibleTopBlock(5)
        model.columnWidthDidChange(from: 534, to: 530)
        #expect(model.pendingScrollAnchor == 4)
        #expect(model.currentTopBlockIndex == 4)
    }

    @Test("Settling without a width change does nothing")
    func settleWithoutChange() throws {
        let model = try makeModel("settle-idle")
        model.reportVisibleTopBlock(2)
        model.columnWidthDidSettle()
        #expect(model.pendingScrollAnchor == nil)
        model.reportVisibleTopBlock(4)
        #expect(model.currentTopBlockIndex == 4)
    }

    @Test("A seek already in flight is kept: the reader asked to go there")
    func seekInFlightWins() throws {
        let model = try makeModel("in-flight")
        model.reportVisibleTopBlock(2)
        model.pendingScrollAnchor = 5

        model.columnWidthWillChange()

        #expect(model.pendingScrollAnchor == 5)
        #expect(model.widthChangeAnchor == 2)
    }

    /// The model is only half of it: the reader has to call it. Read from the
    /// shipped views, as `ReaderViewMountingTests` reads the reader.
    @Test("ReaderView hands the sidebar change off before layout; the surface reports every width change")
    func viewsCallTheReanchor() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ReaderFeatureTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // ReaderFeature
            .appendingPathComponent("Sources/ReaderFeature")
        let reader = try String(
            contentsOf: sources.appendingPathComponent("Views/ReaderView.swift"), encoding: .utf8
        )
        let surface = try String(
            contentsOf: sources.appendingPathComponent("Controls/ReaderControlSurface.swift"), encoding: .utf8
        )
        #expect(reader.contains(".onChange(of: showPersistentSidebar) { _, _ in controlsModel.columnWidthWillChange() }"))
        #expect(reader.contains("controlsModel.columnWidthDidSettle()"))
        #expect(surface.contains("model.columnWidthDidChange(from: oldWidth, to: width)"))
        #expect(surface.contains("model.columnWidthDidSettle()"))
    }
}
