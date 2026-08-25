// Render-guard snapshot tests for the Social profile screen.
//
// Deterministic & hermetic: renders the real screen off-screen with
// `ImageRenderer` (fed by `FakeSocialRepository` — no network, no live clock)
// and asserts a non-empty bitmap. No reference image is committed, so it can't
// flake across renderer versions / CI hosts while still catching layout traps
// and crashes across the light / dark / Dynamic-Type / device-size matrix.
// See docs/VISUAL-QA.md.

import SwiftUI
import Testing
@testable import SocialFeature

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

// MARK: - Profile

@MainActor
@Suite("Social — render guards")
struct SocialRenderGuardTests {

    @Test("ProfileView renders across the matrix (loaded)")
    func loadedMatrix() {
        assertMatrix("Profile (loaded)") {
            ProfileView(repository: FakeSocialRepository.loaded)
        }
    }

    @Test("ProfileView renders its error state")
    func erroredMatrix() {
        assertMatrix("Profile (error)") {
            ProfileView(repository: FakeSocialRepository.errored)
        }
    }

    /// The blocked list is the only screen that can undo a block, so it has to
    /// survive the same matrix as everything else — including accessibility type
    /// sizes, where its two-line status copy is most likely to break.
    @Test("BlockedPeopleView renders across the matrix")
    func blockedPeopleMatrix() {
        assertMatrix("Blocked people") {
            NavigationStack {
                BlockedPeopleView(
                    repository: FakeSocialRepository(
                        blockedUserIds: ["partner-1", "partner-2"],
                        blockedPersonNames: ["partner-1": "Alex Rivera"]
                    )
                )
            }
        }
    }

    @Test("BlockedPeopleView renders with nobody blocked")
    func blockedPeopleEmptyMatrix() {
        assertMatrix("Blocked people (empty)") {
            NavigationStack {
                BlockedPeopleView(repository: FakeSocialRepository())
            }
        }
    }

    /// The strip that WP-SAFE-03 puts in content on the gift and invite screens
    /// carries two stacked banners and a retry button, which is the shape most
    /// likely to break at accessibility type sizes and under RTL — and it is now
    /// on screen in every phase of both surfaces, so a layout trap in it is a
    /// layout trap everywhere.
    @Test("the safety strip renders across the matrix, failure and outcome together")
    func safetyStripMatrix() {
        assertMatrix("Safety strip (failure + outcome)") {
            SafetySurfaceStrip(
                error: "You appear to be offline.",
                reportState: .failed,
                onRetryAction: {},
                onRetryReport: {}
            )
            .padding()
        }
    }

    @Test("the safety strip renders the outcome on its own")
    func safetyStripOutcomeOnlyMatrix() {
        assertMatrix("Safety strip (outcome only)") {
            SafetySurfaceStrip(error: nil, reportState: .queued)
                .padding()
        }
    }
}
