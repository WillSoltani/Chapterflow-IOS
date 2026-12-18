import Foundation
import Testing
@testable import AppFeature

// MARK: - The route to the blocked list
//
// WP-SAFE-02 round 4. A blocked person is filtered out of every surface that
// would lead to them — including the partner detail screen that carries the
// app's only Unblock control — so the blocked list has to be reachable from
// somewhere the block cannot hide. That is Settings, and SettingsFeature cannot
// see SocialFeature, so the route is composed here in the shell. If this seam
// comes apart, blocking is one-way again and every SocialFeature test still
// passes.

@Suite("Blocked-people route")
@MainActor
struct BlockedPeopleRouteTests {

    @Test("the shell can present the blocked list, and it is mutually exclusive")
    func routeIsPresentableAndExclusive() {
        let router = AppRouter()
        #expect(!router.showBlockedPeople)

        router.showBlockedPeople = true
        #expect(router.presentedModal == .blockedPeople)
        #expect(!router.showPaywall)
        #expect(!router.showNotificationInbox)

        // Another modal takes over rather than stacking two sheets on one window.
        router.showNotificationInbox = true
        #expect(!router.showBlockedPeople)

        router.showNotificationInbox = false
        router.showBlockedPeople = true
        router.showBlockedPeople = false
        #expect(router.presentedModal == nil)
    }

    /// The wiring itself, read from the composition source. `SettingsView` hides
    /// its Blocked People row unless a handler is passed, so an unwired shell
    /// would silently remove the only way to undo a block — with no failing
    /// assertion anywhere else in the app.
    @Test("the Settings tab wires the blocked-list route and presents the real screen")
    func settingsTabWiresTheRoute() throws {
        let source = try settingsTabSource()
        #expect(
            source.contains("onShowBlockedPeople:"),
            "Settings no longer passes a blocked-people handler — the row disappears"
        )
        #expect(source.contains("model.showBlockedPeople = true"))
        #expect(
            source.contains("BlockedPeopleView(repository:"),
            "the sheet no longer presents the blocked list"
        )
    }
}

/// Reads the settings-tab composition from the package `Sources` tree relative
/// to this file, so the assertion is deterministic and fixture-free.
private func settingsTabSource(file: StaticString = #filePath) throws -> String {
    let sourceURL = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent() // AppFeatureTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // AppFeature (package root)
        .appendingPathComponent("Sources/AppFeature/AppRootView+SettingsTab.swift")
    return try String(contentsOf: sourceURL, encoding: .utf8)
}
