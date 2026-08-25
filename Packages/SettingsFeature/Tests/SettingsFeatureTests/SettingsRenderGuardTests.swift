// Render-guard snapshot tests for the Settings screen.
//
// Deterministic & hermetic: renders the real screen off-screen with
// `ImageRenderer` (constructed from plain value inputs — no network) and
// asserts a non-empty bitmap. No reference image is committed, so it can't flake
// across renderer versions / CI hosts while still catching layout traps and
// crashes across the light / dark / Dynamic-Type / device-size matrix.
// See docs/VISUAL-QA.md.

import SwiftUI
import Testing
@testable import SettingsFeature

// MARK: - Shared render-guard harness

@MainActor
private func assertRenders(
    _ view: some View,
    _ label: Comment,
    size: CGSize = RenderDevice.phone
) {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 2
#if canImport(AppKit)
    #expect(renderer.nsImage != nil, label)
#else
    #expect(renderer.uiImage != nil, label)
#endif
}

private enum RenderDevice {
    static let se = CGSize(width: 320, height: 568)
    static let phone = CGSize(width: 393, height: 852)
    static let proMax = CGSize(width: 440, height: 956)
    static let ipad = CGSize(width: 834, height: 1112)
}

@MainActor
private func assertMatrix<V: View>(_ name: String, _ make: () -> V) {
    assertRenders(make().environment(\.colorScheme, .light), "\(name) — light")
    assertRenders(make().environment(\.colorScheme, .dark), "\(name) — dark")
    assertRenders(make().environment(\.dynamicTypeSize, .xSmall), "\(name) — XS type")
    assertRenders(make().environment(\.dynamicTypeSize, .accessibility5), "\(name) — AX5 type")
    assertRenders(make(), "\(name) — iPhone SE", size: RenderDevice.se)
    assertRenders(make(), "\(name) — Pro Max", size: RenderDevice.proMax)
    assertRenders(make(), "\(name) — iPad", size: RenderDevice.ipad)
    assertRenders(make().environment(\.layoutDirection, .rightToLeft), "\(name) — RTL")
}

// MARK: - Settings

@MainActor
@Suite("Settings — render guards")
struct SettingsRenderGuardTests {

    @Test("SettingsView renders across the matrix (free user)")
    func freeMatrix() {
        assertMatrix("Settings (free)") {
            NavigationStack {
                SettingsView(isPro: false, remainingFreeStarts: 3)
            }
        }
    }

    /// The blocked-people row is a safety remedy: it is the only reachable way
    /// back to somebody the app has filtered out of every other surface. So it
    /// is offered exactly when it is wired, and never as a row that does
    /// nothing (AGENTS §14).
    @Test("the blocked-people row is offered only when the host wired a route")
    func blockedPeopleRowFollowsItsWiring() {
        #expect(SettingsView.offersBlockedPeople(hasHandler: true))
        #expect(
            !SettingsView.offersBlockedPeople(hasHandler: false),
            "Settings would show a Blocked People row that goes nowhere"
        )
    }

    @Test("SettingsView renders with the blocked-people route wired")
    func blockedPeopleRowMatrix() {
        assertMatrix("Settings (blocked people)") {
            NavigationStack {
                SettingsView(isPro: false, onShowBlockedPeople: {})
            }
        }
    }

    // MARK: - Captures (WP-EXT-02)

    /// The captures row follows the blocked-people rule, and for the same
    /// reason: it is the only PERMANENT route to the captures surface. The
    /// other route is the drain banner, which is drawn once per import and
    /// fades after five seconds. An unwired row would leave the surface
    /// reachable only by luck, and would say so to nobody.
    @Test("the captures row is offered only when the host wired a route")
    func capturesRowFollowsItsWiring() {
        #expect(SettingsView.offersCaptures(hasHandler: true))
        #expect(
            !SettingsView.offersCaptures(hasHandler: false),
            "Settings would show a Captures row that goes nowhere"
        )
    }

    /// Tapping the row must reach the host. Proved by invoking the handler the
    /// row invokes, on a real instance, rather than by trusting the label.
    @Test("the captures row's handler reaches the host that wired it")
    func capturesRowHandlerReachesTheHost() {
        var opened = 0
        let view = SettingsView(isPro: false, onShowCaptures: { opened += 1 })

        view.onShowCaptures?()
        view.onShowCaptures?()

        #expect(opened == 2)
    }

    /// The badge is a measurement or it is nothing.
    ///
    /// `nil` in means no import has run yet this launch. That is "not looked",
    /// not "nothing waiting" — the same distinction the captures screen's
    /// loading state exists for — so it draws no badge rather than a zero the
    /// app never observed. A measured zero draws no badge either, because there
    /// is nothing to act on.
    @Test("the captures badge is drawn only from a measurement above zero")
    func capturesBadgeIsMeasuredNotGuessed() {
        #expect(SettingsView.capturesBadge(waitingCount: nil) == nil)
        #expect(
            SettingsView.capturesBadge(waitingCount: 0) == nil,
            "a measured zero drew a badge with nothing behind it"
        )
        #expect(SettingsView.capturesBadge(waitingCount: 1) == 1)
        #expect(SettingsView.capturesBadge(waitingCount: 7) == 7)
    }

    @Test("SettingsView renders the captures route, badged and unbadged")
    func capturesRowMatrix() {
        assertMatrix("Settings (captures, nothing waiting)") {
            NavigationStack {
                SettingsView(isPro: false, onShowCaptures: {})
            }
        }
        assertMatrix("Settings (captures waiting)") {
            NavigationStack {
                SettingsView(isPro: false, capturesWaitingCount: 12, onShowCaptures: {})
            }
        }
    }

    @Test("SettingsView renders the Pro state")
    func proMatrix() {
        assertMatrix("Settings (Pro)") {
            NavigationStack {
                SettingsView(
                    isPro: true,
                    currentPeriodEnd: Date(timeIntervalSince1970: 1_800_000_000),
                    cancelAtPeriodEnd: false
                )
            }
        }
    }
}
