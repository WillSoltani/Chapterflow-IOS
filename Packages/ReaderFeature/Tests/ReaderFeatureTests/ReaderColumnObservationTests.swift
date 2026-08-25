import SwiftUI
import Testing
import Foundation
import Models
import Persistence
import os
@testable import ReaderFeature

// MARK: - What the reading column observes

/// The other half of the position-signal guard, one level below
/// ``ReaderPositionSignalTests/readerScreenDoesNotObserveThePositionItBuildsTheColumnFrom()``.
///
/// That test asks whether `ReaderView.body` holds a `ReaderPosition`, by walking
/// the view tree it builds. It caught `READER-CLOSE-WEDGE` and it is **blind by
/// construction** to the same cost arriving through a different door: a
/// per-report observable read one level lower, in the column itself, of a value
/// that is not a `ReaderPosition`. That is exactly what happened —
/// `ReaderScrollColumn.body` read `model.citationJump` for the washed block, and
/// `reportVisibleTopBlock` mutated that value on every block the reader crossed,
/// so the deliberately non-lazy column was re-created once per block for as long
/// as somebody read (`READER-WASH-WEDGE`, docs/PerfBudget.md). A structural walk
/// could not see it, and `scripts/perf-budget.sh` — which measures decode,
/// resolve and build — passed.
///
/// So this suite does not read the tree at all. It runs the column's `body`
/// inside `withObservationTracking` and asks the framework what that body
/// actually registered, which is the question. A read the body performs is a
/// read this catches, whatever its type and however it is spelled.
@MainActor
@Suite("The reading column observes only what it must")
struct ReaderColumnObservationTests {

    /// Arming the citation wash must not invalidate the view that builds the
    /// column.
    ///
    /// Read `model.citationWash` (or the whole request) from
    /// ``ReaderScrollColumnContent/body`` again and this is red — including via
    /// the `.task(id:)` and `.accessibilityIdentifier` the wash used to be
    /// carried on, because a modifier argument is evaluated in the body that
    /// applies it. The read belongs in `ReaderCitationWashState` and in
    /// `CitationWashLayer`, both leaves.
    ///
    /// **`ReaderScrollColumnContent`, precisely, and not its wrapper.** A read
    /// added to `ReaderScrollColumn.body` — the four lines that build a
    /// `ScrollViewReader` — is *not* caught here, and could not be by any
    /// tracking assertion: that body registers what those four lines read and
    /// nothing else. It is also not where anything would plausibly be added,
    /// because nothing about the column is written there. The split exists so
    /// that the body which does the work is one a test can evaluate at all; see
    /// ``ReaderScrollColumn/body``.
    @Test("building the reading column does not observe the citation wash")
    func theColumnDoesNotObserveTheCitationWash() throws {
        let model = try ReaderPositionSignalTests.makeModel("column.observation.wash")
        let target = min(3, model.blocks.count - 1)
        try #require(
            target - model.currentTopBlockIndex > ReaderCitationJump.paragraphTolerance,
            "the jump must have a landing to wait for, or nothing is ever armed"
        )
        let column = Self.column(model)

        // A jump also writes `pendingScrollAnchor`, which the column MUST
        // observe — it is how the seek is carried. Clear it first so what is
        // measured below is the wash and nothing else.
        model.jumpToCitation(blockIndex: target)
        model.clearPendingAnchor()

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = column.body
        } onChange: {
            invalidated.withLock { $0 = true }
        }

        model.reportVisibleTopBlock(target)
        try #require(
            model.citationWash.blockIndex == target,
            "the wash did not arm, so this run measured nothing"
        )
        #expect(
            invalidated.withLock { $0 } == false,
            "the column observes the citation wash, so arming it re-creates every block in the chapter"
        )
    }

    /// The positive control, and the reason the test above is not vacuous.
    ///
    /// Building `body` inside `withObservationTracking` has to register *some*
    /// of the model, or "nothing fired" would be the answer to every question
    /// this suite can ask. The seek anchor is the value the column exists to
    /// follow, so it is the honest control: it must fire.
    @Test("the column does observe the seek anchor it is built to follow")
    func theColumnObservesTheSeekAnchor() throws {
        let model = try ReaderPositionSignalTests.makeModel("column.observation.anchor")
        let column = Self.column(model)

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = column.body
        } onChange: {
            invalidated.withLock { $0 = true }
        }

        model.pendingScrollAnchor = 1
        #expect(
            invalidated.withLock { $0 },
            "the column did not observe the anchor — every observation assertion here is vacuous"
        )
    }

    /// And the ordinary case, which is the one that costs: crossing blocks under
    /// a dragging finger, with no citation open at all. Every report reaches
    /// ``ReaderControlsModel/reportVisibleTopBlock(_:)``; none of them may reach
    /// the column.
    @Test("reading a chapter does not invalidate the column once")
    func crossingBlocksDoesNotInvalidateTheColumn() throws {
        let model = try ReaderPositionSignalTests.makeModel("column.observation.scroll")
        try #require(model.blocks.count > 2, "the fixture must have blocks to cross")
        let column = Self.column(model)

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = column.body
        } onChange: {
            invalidated.withLock { $0 = true }
        }

        for index in 1 ..< model.blocks.count {
            model.reportVisibleTopBlock(index)
        }
        #expect(
            invalidated.withLock { $0 } == false,
            "reading the chapter rebuilt the non-lazy column — this is READER-WASH-WEDGE"
        )
    }

    /// The column as it is built in production — ``ReaderScrollColumnContent``,
    /// not its `ScrollViewReader` wrapper.
    ///
    /// That distinction is the whole reason the wrapper exists. `ScrollViewReader`
    /// takes an `@escaping` content closure, so evaluating
    /// `ReaderScrollColumn.body` runs *nothing* the column does and any
    /// observation assertion made against it is green by construction. The
    /// capability the column needs from the proxy is handed down as
    /// `carryColumn`, which a test can supply, so the body under test here is the
    /// body that ships.
    private static func column(_ model: ReaderControlsModel) -> ReaderScrollColumnContent {
        ReaderScrollColumnContent(
            model: model,
            appearance: ReadingAppearance(preferences: model.preferences),
            reportTopBlock: { _ in },
            carryColumn: { _ in }
        )
    }
}
