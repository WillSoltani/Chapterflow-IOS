import Foundation
import Testing
@testable import AppFeature

// MARK: - The durable way in to the captures surface
//
// WP-EXT-02 round 3. `CapturedItemsView` is a real destination with thirteen
// designed states, and until now there was exactly ONE route to it: the drain
// banner. That banner fades after five seconds whenever the drain only imported
// (`AppModel.showCaptureBanner`), and it is drawn at most once per drain. A
// capture imported while the reader was not looking at the screen therefore
// landed somewhere with no way to navigate to it — a destination that exists
// and cannot be reached is not a destination.
//
// The remedy is a permanent entry in Settings, composed in the shell for the
// same reason the blocked-people route is (WP-SAFE-02 round 4): `SettingsView`
// hides a row whose handler is absent, so an unwired shell silently removes the
// only durable way in and every SettingsFeature test still passes.

@Suite("Captures entry point")
@MainActor
struct CaptureEntryPointTests {

    /// The wiring itself, read from the composition source.
    ///
    /// Scraped rather than rendered because the `SettingsView` the shell builds
    /// needs `requiredSessionFeatureModels` — a graph-backed session scope this
    /// lane cannot build deterministically under `--parallel`. The behaviour on
    /// each side of this seam is proved directly: `SettingsView.offersCaptures`
    /// and the row's handler in `SettingsFeatureTests`, and
    /// `AppModel.presentCapturedItems()` plus `capturesWaitingCount` below.
    @Test("the Settings tab wires a durable route to the captures surface")
    func settingsTabWiresTheCapturesRoute() throws {
        let source = try settingsTabComposition()
        #expect(
            source.contains("onShowCaptures:"),
            """
            Settings passes no captures handler — the row disappears and the captures \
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
}

// MARK: - Helpers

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
