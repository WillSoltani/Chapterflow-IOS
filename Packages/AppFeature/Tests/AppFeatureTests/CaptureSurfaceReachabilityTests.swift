import AuthKit
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// MARK: - CaptureSurfaceReachabilityTests

/// Where the captures surface is MOUNTED, which is a different question from
/// whether the model asked for it.
///
/// `ColdLaunchCaptureDrainTests` proves the cold-launch drain runs and sets
/// `showCaptureBanner`. Setting a flag is not mounting a view. Both routes to
/// the surface — the banner and the Settings row — were applied inside
/// `mainTabView`, which `authGatedContent` reaches only for `.signedIn` /
/// `.reauthRequired` / `.reconnecting` AND `sessionScopePhase == .active` AND
/// `hasActiveMatchingSessionScope`; the guest shell does not carry it either.
/// So `HeldCaptureGroup.Kind.signedOut` — "Waiting for you to sign in", "sign
/// in and ChapterFlow will file them into your account" — could not be drawn in
/// the one state it describes, because in that state the app is showing the
/// auth flow, the guest shell or the transition progress view. The flag was
/// set, and nothing on screen read it.
@MainActor
@Suite("Captures surface reachability")
struct CaptureSurfaceReachabilityTests {

    // MARK: - The mount

    /// The composition, read from the root view's own source.
    ///
    /// A source guard rather than a rendered one for the reason every other
    /// guard in this package is: `AppRootView` needs `requiredSessionFeatureModels`
    /// and a graph-backed scope, which this lane cannot build deterministically
    /// under `--parallel`. What it pins is exactly the defect: the mount moving
    /// back inside the signed-in shell.
    @Test("the captures surface is mounted on the root chain, not in the signed-in tab shell")
    func surfaceIsMountedAboveTheAuthGate() throws {
        let source = try appRootViewSource()
        let mount = ".captures" + "Surface(model: model)"

        #expect(
            source.components(separatedBy: mount).count - 1 == 1,
            "the captures surface is mounted \(source.components(separatedBy: mount).count - 1) times"
        )
        let mountIndex = try require(source.range(of: mount)?.lowerBound, mount)
        let bodyIndex = try require(source.range(of: "public var body: some View {")?.lowerBound, "body")
        let shellIndex = try require(
            source.range(of: "private var mainTabView: some View {")?.lowerBound, "mainTabView"
        )

        #expect(bodyIndex < mountIndex, "the captures surface is not on the root view's body chain")
        #expect(
            mountIndex < shellIndex,
            """
            the captures surface is mounted inside `mainTabView` again — the signed-out and \
            account-not-ready states cannot be drawn in the states they describe, because in \
            those states the shell is not on screen.
            """
        )
    }

    /// The states that mount buys, stated as the reason it is on the root
    /// chain: both are produced with no active matching scope, which is exactly
    /// when `mainTabView` is not being drawn.
    @Test("the two states the mount exists for are produced with no signed-in shell on screen")
    func theWithheldShellStatesAreTheOnesMountedAtRoot() async {
        let (outbox, _) = makeOutbox([staged(id: "before-sign-in")])

        let signedOut = await ExtensionCaptureImporter(outbox: outbox).drain(into: .signedOut)
        let notReady = await ExtensionCaptureImporter(outbox: outbox).drain(into: .accountNotReady)

        #expect(HeldCaptureGroup.grouped(signedOut.held).map(\.id)
            == [HeldCaptureGroup.Kind.signedOut.rawValue])
        #expect(HeldCaptureGroup.grouped(notReady.held).map(\.id)
            == [HeldCaptureGroup.Kind.accountNotReady.rawValue])
        // Both need the banner to be drawn somewhere, and both are states in
        // which the model has no active matching scope at all.
        #expect(signedOut.needsAttention)
        #expect(notReady.needsAttention)
    }

    // MARK: - The stale measurement

    /// The second half of the same seam. A signed-out cold launch publishes
    /// `.noSignedInAccount` for every row. Those rows are still published when
    /// the reader signs in, so for the window before the scope-activation drain
    /// re-publishes, a signed-IN reader is being told to sign in.
    @Test("opening an account drops a measurement taken before there was one")
    func openingAnAccountDropsTheSignedOutMeasurement() async {
        let (outbox, _) = makeOutbox([staged(id: "before-sign-in")])
        let model = makeSignedOutCaptureModel()
        await model.reconcileCurrentSession()
        await model.importStagedCaptures(from: outbox)
        #expect(model.captureImport?.held.map(\.reason) == [.noSignedInAccount])
        #expect(model.showCaptureBanner)

        model.invalidateCaptureMeasurement()

        #expect(model.captureImport == nil)
        #expect(model.capturedItems.isEmpty)
        #expect(!model.showCaptureBanner)
        // "Not looked yet", which is true, rather than an instruction that has
        // stopped being true.
        #expect(
            CapturedItemsView.phase(summary: model.captureImport, hasCaptures: false) == .loading
        )
    }

    /// And it does not slam a screen shut under the reader's hand: the sheet
    /// they opened stays open and shows the loading body.
    @Test("dropping a stale measurement leaves an open captures sheet open")
    func invalidationDoesNotCloseTheSheet() async {
        let (outbox, _) = makeOutbox([staged(id: "before-sign-in")])
        let model = makeSignedOutCaptureModel()
        await model.reconcileCurrentSession()
        await model.importStagedCaptures(from: outbox)
        model.presentCapturedItems()
        #expect(model.showCapturedItems)

        model.invalidateCaptureMeasurement()

        #expect(model.showCapturedItems)
        #expect(model.captureImport == nil)
    }

    /// Nothing measured means nothing to drop — and no banner state to churn.
    @Test("invalidating before anything was measured changes nothing")
    func invalidationBeforeAnyDrainIsANoOp() {
        let model = makeSignedOutCaptureModel()
        model.showCapturedItems = true

        model.invalidateCaptureMeasurement()

        #expect(model.captureImport == nil)
        #expect(model.showCapturedItems)
    }

    /// The wiring: the scope-activation handler must drop the stale measurement
    /// BEFORE it schedules the drain. Scheduling first leaves the window open
    /// for a main-actor hop, which is the whole window there was.
    @Test("the scope-activation seam drops the stale measurement before it drains")
    func scopeActivationInvalidatesBeforeItDrains() throws {
        let source = try appRootViewSource()
        let handler = try require(
            source.range(of: "onChange(of: model.sessionScopePhase)")?.upperBound, "scope handler"
        )
        let nextHandler = try require(
            source.range(of: "onChange(of: model.activeScopeInstanceID)")?.lowerBound, "next handler"
        )
        let region = String(source[handler..<nextHandler])
        let invalidate = "model.invalidateCapture" + "Measurement()"
        let drain = "Task { await model.importStaged" + "Captures() }"

        let invalidateIndex = try require(region.range(of: invalidate)?.lowerBound, invalidate)
        let drainIndex = try require(region.range(of: drain)?.lowerBound, drain)
        #expect(invalidateIndex < drainIndex, "the drain is scheduled before the stale reason is dropped")
    }
}

// MARK: - Helpers

private struct SourceNeedleMissing: Error, CustomStringConvertible {
    let needle: String
    var description: String { "source needle not found: \(needle)" }
}

private func require<T>(_ value: T?, _ needle: String) throws -> T {
    guard let value else { throw SourceNeedleMissing(needle: needle) }
    return value
}

/// `AppRootView.swift`, comment lines stripped so a guard cannot match prose.
private func appRootViewSource() throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // AppFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // AppFeature (package root)
        .appending(path: "Sources/AppFeature/AppRootView.swift")
    return try String(contentsOf: url, encoding: .utf8)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.hasPrefix("//") }
        .joined(separator: "\n")
}

/// A model with no signed-in account: every staged row is held, and held with
/// the reason the root-chain mount exists for.
@MainActor
private func makeSignedOutCaptureModel() -> AppModel {
    makeTestAppModel(
        session: SessionManager(tokenStore: InMemoryTokenStore()),
        scopeBuilder: { context in SessionScope(context: context) }
    )
}
