// WP-READER-03 — the reading surface's craft, graded where it is decided.
//
// Three rules live here, and each one is a *value* in production precisely so
// this file can grade it without a device: which band of the column a tap landed
// in, what that band does, and what a citation jump is allowed to claim about
// where the reader ended up. The fourth — that a typeface choice survives the
// app being killed — is graded the only way a persistence claim can honestly be
// graded, by throwing the object away and reading the store back through a new
// one.

import CoreKit
import Foundation
import Models
import os
import Persistence
import SwiftUI
import Testing
import DesignSystem
@testable import ReaderFeature

// MARK: - Tap zones and what they do

@Suite("Reader chrome responds to where the tap landed")
struct ReaderTapZoneTests {

    /// The bands, at the boundaries rather than in the middle of each.
    ///
    /// A rule tested only at 0.1 / 0.5 / 0.9 of the width is a rule whose
    /// boundaries nothing holds, and the boundary is the whole content of a
    /// zone rule: move ``ReaderTapZone/centerFraction`` and only these fail.
    @Test(
        "the centre band is the middle half of the column, at its edges",
        arguments: [
            (0.0, ReaderTapZone.leading),
            (97.0, ReaderTapZone.leading),        // 390 * 0.25 == 97.5
            (98.0, ReaderTapZone.center),
            (195.0, ReaderTapZone.center),
            (292.0, ReaderTapZone.center),
            (293.0, ReaderTapZone.trailing),      // 390 - 97.5
            (390.0, ReaderTapZone.trailing),
        ] as [(CGFloat, ReaderTapZone)]
    )
    func centreBandIsTheMiddleHalf(x: CGFloat, expected: ReaderTapZone) {
        #expect(ReaderTapZone.zone(atX: x, width: 390) == expected)
    }

    /// A column with no width has no bands. It answers `center`, which is the
    /// action every state can perform — never "nothing happened".
    @Test("a column with no measured width still routes the tap somewhere")
    func zeroWidthColumnStillActs() {
        #expect(ReaderTapZone.zone(atX: 0, width: 0) == .center)
        #expect(ReaderTapZone.zone(atX: 120, width: -1) == .center)
    }

    @Test("tapping the centre toggles the chrome, not just the toolbar")
    func centreTapTogglesChrome() {
        #expect(ReaderTapAction.action(for: .center, chromeHidden: false) == .toggleChrome)
    }

    @Test("tapping a side band toggles the toolbar and leaves the chrome alone")
    func sideTapTogglesToolbarOnly() {
        #expect(ReaderTapAction.action(for: .leading, chromeHidden: false) == .toggleToolbar)
        #expect(ReaderTapAction.action(for: .trailing, chromeHidden: false) == .toggleToolbar)
    }

    /// The rule that is not about zones: immersion must never be a room with no
    /// door. With the chrome hidden there is no visible control at all, so a
    /// side tap that toggled an invisible toolbar would be a tap that appears
    /// to do nothing — and the only way out would be to guess where the centre
    /// of the page is.
    @Test("while the chrome is hidden, every tap brings it back")
    func anyTapLeavesImmersion() {
        for zone in ReaderTapZone.allCases {
            #expect(
                ReaderTapAction.action(for: zone, chromeHidden: true) == .toggleChrome,
                "a tap in the \(zone) band left the reader with no way out of immersion"
            )
        }
    }

    /// And the same rule applied, through the model the surface actually calls —
    /// so the wiring is graded, not only the rule.
    @MainActor
    @Test("a centre tap on the reading surface enters and leaves immersion")
    func centreTapDrivesTheModel() throws {
        let model = try ReaderCraftFixtures.controlsModel(suite: "craft.tap.centre")
        #expect(model.isFocusModeActive == false)

        #expect(model.handleReadingSurfaceTap(atX: 195, columnWidth: 390) == .toggleChrome)
        #expect(model.isFocusModeActive)
        #expect(model.isToolbarVisible == false, "immersion must take the toolbar with it")

        // From inside immersion, a tap in a SIDE band still gets the reader out.
        #expect(model.handleReadingSurfaceTap(atX: 8, columnWidth: 390) == .toggleChrome)
        #expect(model.isFocusModeActive == false)
        #expect(model.isToolbarVisible)
    }

    @MainActor
    @Test("a side tap hides the toolbar without entering immersion")
    func sideTapLeavesTheChromeAlone() throws {
        let model = try ReaderCraftFixtures.controlsModel(suite: "craft.tap.side")
        #expect(model.handleReadingSurfaceTap(atX: 8, columnWidth: 390) == .toggleToolbar)
        #expect(model.isToolbarVisible == false)
        #expect(
            model.isFocusModeActive == false,
            "a side tap must not hide the navigation and status bars"
        )
    }
}

// MARK: - Citation jump and the wash

@Suite("A citation jump washes where the reader landed")
struct ReaderCitationJumpTests {

    /// The product promise, at its bound: within one paragraph of the cited
    /// block the wash is armed; one block further and it is not.
    ///
    /// It is armed on the block the reader was **measured** at, not on the block
    /// that was asked for. That is the difference between "you are here" and
    /// "you were supposed to be here", and it is the whole reason this state
    /// exists rather than the wash simply following `pendingScrollAnchor`.
    @Test(
        "a landing within one block of the citation is washed, and further is not",
        arguments: [
            (9, true), (10, true), (11, true),   // target 10, tolerance 1
            (8, false), (12, false),
        ] as [(Int, Bool)]
    )
    func washFollowsTheLandingWithinOneBlock(landing: Int, washes: Bool) {
        var jump = ReaderCitationJump()
        jump.request(target: 10, measuredBlockIndex: 0)
        #expect(jump.isWashing == false, "nothing may be washed before a landing is measured")

        jump.observe(measuredBlockIndex: landing)
        #expect(jump.isWashing == washes)
        if washes {
            #expect(
                jump.washedBlockIndex == landing,
                "the wash must be on the block the reader is at, not the one asked for"
            )
        }
    }

    /// A seek reports every block it crosses. Those crossings must not spend the
    /// request, and they must not wash the blocks passed through on the way.
    @Test("blocks crossed on the way to the citation are not washed")
    func crossingsOnTheWayAreNotWashed() {
        var jump = ReaderCitationJump()
        jump.request(target: 12, measuredBlockIndex: 0)
        for crossed in 1...5 {
            jump.observe(measuredBlockIndex: crossed)
            #expect(jump.isWashing == false, "block \(crossed) was washed on the way past")
        }
        jump.observe(measuredBlockIndex: 12)
        #expect(jump.washedBlockIndex == 12)
    }

    /// The bound, and it fails closed: a request whose landing never arrives is
    /// abandoned silently rather than washing a block the reader reached by
    /// hand, minutes later.
    @Test("a jump that never lands is abandoned rather than washing something else")
    func aJumpThatNeverLandsIsAbandoned() {
        var jump = ReaderCitationJump()
        jump.request(target: 40, measuredBlockIndex: 0)
        for report in 1...ReaderCitationJump.reportBudget {
            jump.observe(measuredBlockIndex: report)
        }
        #expect(jump.isWashing == false)
        // And it stays closed: arriving at the cited block later, by scrolling,
        // is not the citation jump landing.
        jump.observe(measuredBlockIndex: 40)
        #expect(
            jump.isWashing == false,
            "an expired jump washed a block the reader reached on their own"
        )
    }

    /// Citing the passage already on screen has no seek to measure, so there is
    /// no landing report coming. It is armed at once rather than left waiting
    /// for a report that will never arrive.
    @Test("citing the passage already on screen washes it immediately")
    func citingWhereTheReaderAlreadyIsWashesAtOnce() {
        var jump = ReaderCitationJump()
        jump.request(target: 4, measuredBlockIndex: 4)
        #expect(jump.washedBlockIndex == 4)
    }

    /// And a citation one paragraph from the reading line washes the **cited**
    /// block, not the one the reader happens to be at.
    ///
    /// There is no carrying here and so no landing to measure — the passage is
    /// already on screen. Arming on the measured block instead would point at
    /// the paragraph next to the answer's source and then never correct itself,
    /// because the request is closed and no crossing is coming.
    @Test("a citation a paragraph away washes the cited block, not the current one")
    func citingOneParagraphAwayWashesTheCitedBlock() {
        var jump = ReaderCitationJump()
        jump.request(target: 4, measuredBlockIndex: 3)
        #expect(jump.washedBlockIndex == 4)
    }

    /// The fade-out is `.task(id: washToken)`. Re-jumping to the block already
    /// washed has to restart those two seconds, and a token that did not move
    /// would leave the second wash inheriting the tail of the first one's timer.
    @Test("re-arming the wash on the same block restarts its two seconds")
    func reArmingTheSameBlockMovesTheToken() {
        var jump = ReaderCitationJump()
        jump.request(target: 3, measuredBlockIndex: 3)
        let first = jump.washToken
        jump.clearWash()
        jump.request(target: 3, measuredBlockIndex: 3)
        #expect(jump.washToken != first)
    }

    @Test("the wash lasts the two seconds the design language specifies")
    func washDurationIsTheSpecifiedTwoSeconds() {
        #expect(ReaderCitationJump.washDuration == .seconds(2))
    }

    /// The wash's two states have two distinct names, carried on the column and
    /// never on the washed block, whose identifier is how
    /// `JourneyRobot.placement(of:)` finds a chapter block by its text.
    ///
    /// **What this does not claim.** That a UI lane can read them. See
    /// ``ReaderCitationJump/Wash/columnAccessibilityIdentifier`` — the identifier
    /// is applied to a view that is deliberately not an accessibility element,
    /// and no journey can reach a wash anyway.
    @Test("the wash reports its state through the reading column's identifier")
    func washStateIsReadableFromTheAccessibilityTree() {
        var jump = ReaderCitationJump()
        #expect(jump.columnAccessibilityIdentifier == "reader.column.wash.off")
        jump.request(target: 2, measuredBlockIndex: 2)
        #expect(jump.columnAccessibilityIdentifier == "reader.column.wash.on")
        jump.clearWash()
        #expect(jump.columnAccessibilityIdentifier == "reader.column.wash.off")
    }

    /// And the whole path, through the model the reader actually drives: the
    /// jump goes out as the same `pendingScrollAnchor` every other seek in this
    /// reader uses, and the wash arrives from the measured position sink.
    @MainActor
    @Test("a citation jump travels as a seek and washes from the measured position")
    func theModelJumpsAndWashesFromTheMeasuredPosition() throws {
        let model = try ReaderCraftFixtures.controlsModel(suite: "craft.citation.model")
        let target = min(3, model.blocks.count - 1)
        try #require(model.blocks.count > 1, "the fixture chapter must have blocks to jump between")

        model.jumpToCitation(blockIndex: target)
        #expect(
            model.pendingScrollAnchor == target,
            "a citation jump must move the reader through the one seek seam"
        )
        #expect(
            model.citationWash.isWashing == (target == model.currentTopBlockIndex),
            "nothing may be washed before the column has reported a landing"
        )

        model.reportVisibleTopBlock(target)
        #expect(model.citationWash.blockIndex == target)

        model.clearCitationWash()
        #expect(model.citationWash.isWashing == false)
    }

    /// A jump past the end of the chapter is clamped like every other seek —
    /// and the wash follows the clamp, because the clamped block is where the
    /// reader actually ends up.
    @MainActor
    @Test("a citation past the end of the chapter clamps instead of trapping")
    func aCitationPastTheEndClamps() throws {
        let model = try ReaderCraftFixtures.controlsModel(suite: "craft.citation.clamp")
        let last = model.blocks.count - 1
        model.jumpToCitation(blockIndex: 9_999)
        #expect(model.pendingScrollAnchor == last)
        model.reportVisibleTopBlock(last)
        #expect(model.citationWash.blockIndex == last)
    }

    /// **`READER-WASH-WEDGE`, the model half.** Reading a chapter must not move
    /// the wash the view layer observes.
    ///
    /// The open request moves on every block the reader crosses — that is what
    /// ``ReaderCitationJump/reportBudget`` is counted in — and it used to live on
    /// the model as one plain `@Observable` property together with the wash. A
    /// `mutating` call on such a property goes through the macro's `_modify`
    /// accessor, which notifies without comparing and does not care that
    /// ``ReaderCitationJump/observe(measuredBlockIndex:)`` returns at its first
    /// `guard` when no jump is open. Every crossing report published, and the
    /// reading column — which read the value to find the washed block — was
    /// re-created once per block, non-lazily, for as long as somebody read.
    ///
    /// **The bound on this test, stated.** It grades the property the view layer
    /// is given, ``ReaderControlsModel/citationWash``. It does *not* see a view
    /// reaching past that for something noisier; that is
    /// `ReaderColumnObservationTests`, which asks the framework what the column's
    /// body actually registered. Neither covers the other.
    @MainActor
    @Test("crossing blocks with no citation open publishes nothing")
    func anOrdinaryScrollDoesNotPublishTheWash() throws {
        let model = try ReaderCraftFixtures.controlsModel(suite: "craft.citation.wedge")
        try #require(model.blocks.count > 2, "the fixture must have blocks to cross")

        let scrollPublished = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = model.citationWash
        } onChange: {
            scrollPublished.withLock { $0 = true }
        }

        for index in 1 ..< model.blocks.count {
            model.reportVisibleTopBlock(index)
        }
        #expect(
            scrollPublished.withLock { $0 } == false,
            "an ordinary scroll invalidated every observer of the wash"
        )

        // Not vacuous: the same tracking, on the same property, sees a wash that
        // really is armed. Without this the assertion above would also pass on a
        // model that had stopped publishing the wash at all.
        let armPublished = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = model.citationWash
        } onChange: {
            armPublished.withLock { $0 = true }
        }

        let target = 0
        try #require(
            abs(model.currentTopBlockIndex - target) > ReaderCitationJump.paragraphTolerance,
            "the reader must be far enough away that the jump has a landing to wait for"
        )
        model.jumpToCitation(blockIndex: target)
        model.reportVisibleTopBlock(target)
        #expect(
            armPublished.withLock { $0 },
            "arming the wash published nothing — this lane proves nothing"
        )
    }

    /// **`READER-WASH-WEDGE`, the attribute half** — which the test above does
    /// not grade, and was once claimed to.
    ///
    /// docs/PerfBudget.md offered "removing `@ObservationIgnored` from the
    /// request makes `anOrdinaryScrollDoesNotPublishTheWash` red" as the red
    /// proof for that attribute. Re-measured in this worktree: it does not. That
    /// test stays green, because Observation registers and invalidates **per
    /// keypath** — it reads only ``ReaderControlsModel/citationWash``, and an
    /// `_modify` on the distinct ``ReaderControlsModel/citationRequest`` keypath
    /// cannot invalidate an observer that never touched it. The property split
    /// alone carries that test, so the attribute shipped with nothing standing
    /// under it.
    ///
    /// This is what stands under it, and it is not a duplicate: it reads the
    /// request itself, which is what a view reaching past the wash for the
    /// target or the budget would do. With the attribute that read registers
    /// nothing and the noisiest sequence the request has — a chapter crossed
    /// block by block, a jump opened on it, a landing arming a wash on it —
    /// stays silent. Without it, the first block crossed invalidates that
    /// reader, and the wedge's door is open again.
    @MainActor
    @Test("the citation request is outside the observable surface entirely")
    func theCitationRequestIsNotObservable() throws {
        let model = try ReaderCraftFixtures.controlsModel(suite: "craft.citation.request")
        try #require(model.blocks.count > 2, "the fixture must have blocks to cross")

        let requestPublished = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = model.citationRequest
        } onChange: {
            requestPublished.withLock { $0 = true }
        }

        for index in 1 ..< model.blocks.count {
            model.reportVisibleTopBlock(index)
        }
        let target = 0
        try #require(
            abs(model.currentTopBlockIndex - target) > ReaderCitationJump.paragraphTolerance,
            "the reader must be far enough away that the jump has a landing to wait for"
        )
        model.jumpToCitation(blockIndex: target)
        model.reportVisibleTopBlock(target)

        // Not vacuous, and self-contained: the tracked property demonstrably
        // moved inside the window above — `observe` ran once per block crossed,
        // the jump opened a request on it, and the landing armed a wash on it.
        // A green here is therefore "the read registered nothing", never "the
        // value never changed".
        try #require(
            model.citationRequest.washedBlockIndex == target,
            "the request never moved, so this run measured nothing"
        )
        #expect(
            requestPublished.withLock { $0 } == false,
            "reading the citation request registers an observation — the attribute is gone"
        )
    }
}

// MARK: - Motion

@Suite("Reader motion collapses to a cross-fade under Reduce Motion")
struct ReaderMotionTests {

    /// The Reduce Motion branch, asserted on the `Transaction` the wash is
    /// actually applied with — which is what DESIGN_LANGUAGE_SPEC §Conformance
    /// asks of a named transition, and what a still frame can never show.
    @Test("the wash springs normally and cross-fades under Reduce Motion")
    func washMotionCollapsesToTheCrossFadeCurve() {
        #expect(ReaderMotion.wash(reduceMotion: false) == Motion.standard)
        #expect(ReaderMotion.wash(reduceMotion: true) == Motion.quick)

        #expect(ReaderMotion.washTransaction(reduceMotion: true).animation == Motion.quick)
        #expect(ReaderMotion.washTransaction(reduceMotion: false).animation == Motion.standard)
    }

    /// Reduce Motion means *cross-fade instead of movement*, not *no
    /// transition*. A wash that snapped on and off would be a flash, which is
    /// worse for the people the setting exists for than the fade it replaces.
    @Test("Reduce Motion does not disable the transition, it replaces it")
    func reduceMotionDoesNotDisableAnimation() {
        #expect(ReaderMotion.washTransaction(reduceMotion: true).disablesAnimations == false)
    }

    @Test("chrome uses the state-change curve in both settings")
    func chromeUsesTheStateChangeCurve() {
        #expect(ReaderMotion.chrome(reduceMotion: false) == Motion.quick)
        #expect(ReaderMotion.chrome(reduceMotion: true) == Motion.quick)
    }
}

// MARK: - Typeface durability

@Suite("The reader's typeface choice is durable and account-scoped")
struct ReaderTypefaceTests {

    private func store(_ suite: String) throws -> (KeyValueStore, UserDefaults) {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (KeyValueStore(defaults: defaults, keyPrefix: "account.abc."), defaults)
    }

    @MainActor
    @Test("a typeface chosen in one launch is the typeface the next launch opens with")
    func typefaceSurvivesRelaunch() throws {
        let (store, defaults) = try store("craft.typeface.relaunch")
        defer { defaults.removePersistentDomain(forName: "craft.typeface.relaunch") }

        let firstLaunch = ReaderTypographySettings(store: store)
        #expect(firstLaunch.typeface == .serif, "the reader opens on the serif by default")
        #expect(firstLaunch.select(.sans))

        // Relaunch: a brand-new owner over the same durable store. Nothing is
        // carried over in memory.
        let secondLaunch = ReaderTypographySettings(store: store)
        #expect(secondLaunch.typeface == .sans)
    }

    /// The choice is written under the account's own key prefix, so another
    /// account's reader opens on its own face rather than inheriting this one.
    @MainActor
    @Test("another account does not inherit this account's typeface")
    func typefaceIsAccountScoped() throws {
        let suite = "craft.typeface.accounts"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let accountA = ReaderTypographySettings(
            store: KeyValueStore(defaults: defaults, keyPrefix: "account.a.")
        )
        #expect(accountA.select(.sans))

        let accountB = ReaderTypographySettings(
            store: KeyValueStore(defaults: defaults, keyPrefix: "account.b.")
        )
        #expect(accountB.typeface == .serif)
    }

    /// Fail-closed: when the durable write cannot happen, the reader is left
    /// looking at the face they already had. A control that changed the page and
    /// then silently reverted on relaunch is exactly the false success the
    /// honest-state doctrine forbids.
    @MainActor
    @Test("a choice that could not be written is not adopted either")
    func aRefusedWriteChangesNothing() throws {
        let (store, defaults) = try store("craft.typeface.refused")
        defer { defaults.removePersistentDomain(forName: "craft.typeface.refused") }

        let permit = SessionWorkPermit()
        permit.invalidate()
        let settings = ReaderTypographySettings(store: store, workPermit: permit)

        #expect(settings.select(.sans) == false)
        #expect(settings.typeface == .serif, "the page changed face on a write that never happened")
        #expect(ReaderTypographySettings(store: store).typeface == .serif)
    }

    /// A face this build has never heard of leaves the reader with a readable
    /// page, not with no page.
    @Test("an unknown recorded face decodes to the default rather than failing")
    func unknownRecordedFaceFallsBack() {
        var record = ReaderTypographyRecord(typeface: .sans)
        record.typefaceRaw = "fraktur"
        #expect(record.typeface == .serif)
    }

    /// The face reaches the page. Without this, `ReadingAppearance` could carry
    /// the choice while `ReaderBodyText` went on rendering one hard-wired
    /// design — which is what it did before WP-READER-03.
    @MainActor
    @Test("the chosen face is the design the reading appearance carries")
    func theChosenFaceReachesTheAppearance() throws {
        let suite = "craft.typeface.appearance"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = AppPreferences(defaults: defaults)
        #expect(ReadingAppearance(preferences: preferences, typeface: .serif).typeface.design == .serif)
        #expect(ReadingAppearance(preferences: preferences, typeface: .sans).typeface.design == .default)
    }
}

// MARK: - Fixtures

enum ReaderCraftFixtures {

    /// A loaded controls model over the package's preview chapter, on a
    /// throwaway defaults suite so no two tests share durable state.
    @MainActor
    static func controlsModel(suite: String) throws -> ReaderControlsModel {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return ReaderControlsModel(
            chapter: previewChapterRaw,
            bookId: "atomic-habits",
            variantFamily: .emh,
            preferences: AppPreferences(defaults: defaults),
            store: KeyValueStore(defaults: defaults, keyPrefix: "account.craft.")
        )
    }
}
