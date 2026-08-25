import AuthKit
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// MARK: - The durable way in to the captures surface
//
// WP-EXT-02 round 3. `CapturedItemsView` is a real destination with four
// top-level bodies and seven held-capture states, and until now there was
// exactly ONE route to it: the drain banner. That banner is drawn at most once
// per drain and fades after five seconds whenever the drain only imported
// (`AppModel.showCaptureBanner`). A capture imported while the reader was not
// looking at the screen therefore landed somewhere with no way to navigate to
// it — a destination that exists and cannot be reached is not a destination.
//
// The remedy is a permanent entry in Settings, composed in the shell for the
// same reason the blocked-people route is (WP-SAFE-02 round 4): `SettingsView`
// withholds a section whose handler is absent, so an unwired shell silently
// removes the only durable way in and every SettingsFeature test still passes.

@Suite("Captures entry point")
@MainActor
struct CaptureEntryPointTests {

    /// The wiring itself, read from the composition source.
    ///
    /// Scraped rather than rendered because the `SettingsView` the shell builds
    /// needs `requiredSessionFeatureModels` — a graph-backed session scope this
    /// lane cannot build deterministically under `--parallel`. The behaviour on
    /// each side of this seam is proved directly: `SettingsView.offersCaptures`,
    /// `SettingsView.capturesBadge` and the row's own handler in
    /// `SettingsRenderGuardTests`, and `AppModel.presentCapturedItems()` plus
    /// `capturesWaitingCount` below.
    @Test("the Settings tab wires a durable route to the captures surface")
    func settingsTabWiresTheCapturesRoute() throws {
        let source = try settingsTabComposition()
        #expect(
            source.contains("onShowCaptures:"),
            """
            Settings passes no captures handler — the section disappears and the captures \
            surface is reachable only from a banner that fades.
            """
        )
        #expect(
            source.contains("model.presentCapturedItems()"),
            "the Settings captures row no longer opens the captures surface"
        )
        #expect(
            source.contains("capturesWaitingCount: model.capturesWaitingCount"),
            "the Settings captures row no longer carries the measured waiting count"
        )
    }

    // MARK: - The count the entry shows

    /// Before anything has been drained there is no count, and the entry must
    /// not invent one. A zero here would be a badge claiming an observation the
    /// app never made — the same "unknown reported as empty" the whole import
    /// seam is built to refuse.
    @Test("nothing is counted before anything is measured")
    func noCountBeforeADrain() {
        let model = makeSignedOutModel()

        #expect(model.captureImport == nil)
        #expect(model.capturesWaitingCount == nil)
    }

    /// The number on the entry is the number of rows actually still staged.
    ///
    /// Measured against the outbox itself, not against the summary that
    /// produced it: a badge that agreed with the drain's own bookkeeping while
    /// disagreeing with the store would be self-consistent and wrong.
    @Test("the entry count matches what is still waiting in the store")
    func entryCountMatchesTheStore() async {
        let (outbox, _) = makeOutbox([
            staged(id: "entry-1"), staged(id: "entry-2"), staged(id: "entry-3"),
        ])
        let model = makeSignedOutModel()
        await model.reconcileCurrentSession()

        await model.importStagedCaptures(from: outbox)

        #expect(model.capturesWaitingCount == 3)
        #expect(model.capturesWaitingCount == outbox.readForImport().rows.count)
        #expect(model.capturesWaitingCount == model.captureImport?.held.count)
    }

    /// One capture removed from the store moves the badge with it. Pins that
    /// the count tracks the store rather than a number taken once and kept.
    @Test("the entry count follows the store down as well as up")
    func entryCountFollowsTheStore() async {
        let (outbox, _) = makeOutbox([
            staged(id: "moves-1"), staged(id: "moves-2"), staged(id: "moves-3"),
        ])
        let model = makeSignedOutModel()
        await model.reconcileCurrentSession()
        await model.importStagedCaptures(from: outbox)
        #expect(model.capturesWaitingCount == 3)

        #expect(outbox.removeImported(id: "moves-2") == .removed)
        await model.importStagedCaptures(from: outbox)

        #expect(model.capturesWaitingCount == 2)
        #expect(model.capturesWaitingCount == outbox.readForImport().rows.count)
    }

    /// Captures that ARE filed are not waiting on anybody, so they are not in
    /// the count. Badging finished work asks the reader to act on nothing.
    @Test("an import that placed everything leaves nothing to count")
    func placedCapturesAreNotCounted() async {
        let (outbox, _) = makeOutbox([staged(id: "placed-1"), staged(id: "placed-2")])
        let destination = makeDestination()
        let model = makeSignedOutModel()

        model.captureImport = await ExtensionCaptureImporter(outbox: outbox)
            .drain(into: .ready(destination))

        #expect(model.captureImport?.importedCount == 2)
        #expect(model.capturesWaitingCount == 0)
    }

    // MARK: - What the entry opens

    /// The entry reaches the surface, and reaches it with the held captures on
    /// it — the exact thing the banner-only route lost the moment it faded.
    @Test("the durable entry opens the captures surface with the held items on it")
    func entryOpensTheSurfaceWithHeldItems() async {
        let (outbox, _) = makeOutbox([staged(id: "door-1"), staged(id: "door-2")])
        let model = makeSignedOutModel()
        await model.reconcileCurrentSession()
        await model.importStagedCaptures(from: outbox)

        // The banner has already come and gone. This is the state the entry
        // exists for, and the state in which nothing used to lead anywhere.
        model.showCaptureBanner = false
        #expect(!model.showCapturedItems)

        model.presentCapturedItems()

        #expect(model.showCapturedItems)
        let phase = CapturedItemsView.phase(
            summary: model.captureImport,
            hasCaptures: !model.capturedItems.isEmpty
        )
        #expect(phase == .list)
        let groups = HeldCaptureGroup.grouped(model.captureImport?.held ?? [])
        #expect(groups.flatMap(\.captures).map(\.id).sorted() == ["door-1", "door-2"])
    }

    /// An empty inbox is still a place the reader may go and look. The entry is
    /// permanent, so it opens the screen in its designed empty state rather
    /// than refusing to open at all (G-3).
    @Test("the entry opens the surface even with nothing captured")
    func entryOpensOnAnEmptyInbox() async {
        let (outbox, _) = makeOutbox([])
        let model = makeSignedOutModel()
        await model.reconcileCurrentSession()
        await model.importStagedCaptures(from: outbox)

        model.presentCapturedItems()

        #expect(model.showCapturedItems)
        #expect(model.capturesWaitingCount == 0)
        #expect(
            CapturedItemsView.phase(
                summary: model.captureImport, hasCaptures: !model.capturedItems.isEmpty
            ) == .empty
        )
    }

    /// The banner is a receipt; this is a door. Opening the door retires the
    /// receipt, because the reader is now looking at what it pointed at.
    @Test("opening the surface from the entry retires the banner")
    func entryRetiresTheBanner() {
        let model = makeSignedOutModel()
        model.showCaptureBanner = true

        model.presentCapturedItems()

        #expect(model.showCapturedItems)
        #expect(!model.showCaptureBanner)
    }
}

// MARK: - CapturedItemsPhaseTests

/// The fourth designed state of the captures screen, which had only its own
/// source to vouch for it.
///
/// The held groups have been pinned since round 1 (`HeldCaptureStateTests`),
/// and `unreachable` versus `empty` is decided from a summary those tests
/// already drive. `loading` was a `ViewBuilder` branch and nothing else:
/// collapsing it into `empty` — putting "Nothing captured yet" in front of a
/// reader nothing has yet been read for, which is the precise failure this
/// whole seam exists to refuse — broke no test in the package.
///
/// ``CapturedItemsView/phase(summary:hasCaptures:)`` makes that choice a total,
/// pure function of the two observations it is made from, so every branch
/// including `loading` is driven here rather than eyeballed.
@MainActor
@Suite("Captured items — screen phase")
struct CapturedItemsPhaseTests {

    /// The distinction the loading state exists for: no drain yet is not an
    /// empty outbox.
    @Test("before any drain the screen is loading, not empty")
    func noSummaryIsLoading() {
        #expect(CapturedItemsView.phase(summary: nil, hasCaptures: false) == .loading)
        #expect(CapturedItemsView.phase(summary: nil, hasCaptures: true) == .loading)

        let measuredEmpty = CaptureImportSummary()
        #expect(measuredEmpty.isEmpty)
        #expect(
            CapturedItemsView.phase(summary: measuredEmpty, hasCaptures: false) == .empty,
            "a measured empty outbox must not be shown as still loading"
        )
    }

    /// The same distinction on the production model, driven through the real
    /// drain rather than a hand-built summary: the screen is loading until the
    /// model has actually looked, and empty only once it has.
    @Test("the live screen is loading until its first drain reports")
    func liveModelIsLoadingUntilItsFirstDrain() async {
        let model = makeSignedOutModel()
        await model.reconcileCurrentSession()

        #expect(livePhase(of: model) == .loading)

        let (outbox, _) = makeOutbox([])
        await model.importStagedCaptures(from: outbox)

        #expect(livePhase(of: model) == .empty)
    }

    /// And it goes back to loading when the account's captures are cleared off
    /// the screen at sign-out: nothing has been measured for the next reader
    /// either.
    @Test("presentation reset returns the screen to loading, not to empty")
    func presentationResetReturnsToLoading() async {
        let model = makeSignedOutModel()
        await model.reconcileCurrentSession()
        let (outbox, _) = makeOutbox([])
        await model.importStagedCaptures(from: outbox)
        #expect(livePhase(of: model) == .empty)

        model.resetExtensionInboxPresentation()

        #expect(livePhase(of: model) == .loading)
    }

    /// A store that could not be opened reports neither captures nor their
    /// absence, and gets its own body rather than the empty one.
    @Test("an unreachable store is its own state, never the empty one")
    func unreachableIsItsOwnPhase() {
        var unreachable = CaptureImportSummary()
        unreachable.sharedStorageIsUnavailable = true

        #expect(CapturedItemsView.phase(summary: unreachable, hasCaptures: false) == .unreachable)
        // Beside captures this account already holds, the same fact becomes a
        // section on the list instead of the whole screen.
        #expect(CapturedItemsView.phase(summary: unreachable, hasCaptures: true) == .list)
    }

    @Test("anything needing attention draws the list, even with no imported captures")
    func attentionDrawsTheList() {
        var held = CaptureImportSummary()
        held.held = [HeldCapture(staged: staged(id: "waiting"), reason: .noSignedInAccount)]
        #expect(CapturedItemsView.phase(summary: held, hasCaptures: false) == .list)

        var quarantined = CaptureImportSummary()
        quarantined.quarantinedRowCount = 1
        #expect(CapturedItemsView.phase(summary: quarantined, hasCaptures: false) == .list)

        var unreadable = CaptureImportSummary()
        unreadable.payloadIsUnreadable = true
        #expect(CapturedItemsView.phase(summary: unreadable, hasCaptures: false) == .list)
    }

    /// Every phase the screen declares must be one this function can produce.
    /// A case nothing selects is a body no reader can ever see.
    @Test("every declared phase is reachable from some pair of observations")
    func everyPhaseIsReachable() {
        var unreachable = CaptureImportSummary()
        unreachable.sharedStorageIsUnavailable = true
        var held = CaptureImportSummary()
        held.held = [HeldCapture(staged: staged(id: "waiting"), reason: .noSignedInAccount)]

        let produced: Set<CapturedItemsView.Phase> = [
            CapturedItemsView.phase(summary: nil, hasCaptures: false),
            CapturedItemsView.phase(summary: unreachable, hasCaptures: false),
            CapturedItemsView.phase(summary: CaptureImportSummary(), hasCaptures: false),
            CapturedItemsView.phase(summary: held, hasCaptures: false),
        ]

        #expect(produced == Set(CapturedItemsView.Phase.allCases))
    }
}

// MARK: - Helpers

/// A model with no signed-in account, so every staged row is held and the
/// entry's count is the outbox's own row count.
@MainActor
private func makeSignedOutModel() -> AppModel {
    makeTestAppModel(
        session: SessionManager(tokenStore: InMemoryTokenStore()),
        scopeBuilder: { context in SessionScope(context: context) }
    )
}

/// The phase the live screen would draw for what the model currently holds.
@MainActor
private func livePhase(of model: AppModel) -> CapturedItemsView.Phase {
    CapturedItemsView.phase(
        summary: model.captureImport,
        hasCaptures: !model.capturedItems.isEmpty
    )
}

/// Reads the settings-tab composition from the package `Sources` tree relative
/// to this file, so the assertion is deterministic and fixture-free.
private func settingsTabComposition(file: StaticString = #filePath) throws -> String {
    let url = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent()   // AppFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // AppFeature (package root)
        .appending(path: "Sources/AppFeature/AppRootView+SettingsTab.swift")
    return try String(contentsOf: url, encoding: .utf8)
}
