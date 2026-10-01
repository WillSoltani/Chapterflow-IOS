// Render guards for the W2-PAYWALL notice states (Ask-to-Buy, unconfirmed
// purchase, restore outcomes, needs help): renders the real screen off-screen
// with `ImageRenderer` at phone size, light/dark and AX5 type, and asserts a
// non-empty bitmap (same harness as PaywallRenderGuardTests).

import SwiftUI
import Testing
@testable import PaywallFeature

@MainActor
@Suite("Paywall — notice render guards")
struct PaywallNoticeRenderGuardTests {

    private func renders(_ view: some View) -> Bool {
        let renderer = ImageRenderer(content: view.frame(width: 393, height: 852))
        renderer.scale = 2
#if canImport(AppKit)
        return renderer.nsImage != nil
#else
        return renderer.uiImage != nil
#endif
    }

    @Test("every notice state renders in light, dark and AX5")
    func noticeStatesRender() {
        let models: [(String, () -> PaywallModel)] = [
            ("pending approval", { previewPaywallModelWithNotices(purchaseState: .pendingApproval) }),
            ("awaiting confirmation", { previewPaywallModelWithNotices(purchaseState: .awaitingConfirmation) }),
            ("nothing to restore", { previewPaywallModelWithNotices(restoreOutcome: .nothingToRestore) }),
            ("restore not confirmed", { previewPaywallModelWithNotices(restoreOutcome: .foundButNotConfirmed) }),
            ("restore failed", { previewPaywallModelWithNotices(restoreOutcome: .failed("Offline")) }),
            ("needs help", {
                previewPaywallModelWithNotices(needsHelp: PurchaseNeedsHelp(reason: .familySharingUnsupported))
            }),
        ]
        for (name, make) in models {
            #expect(!make().notices.isEmpty, "\(name) has a notice")
            #expect(renders(PaywallView(model: make()).environment(\.colorScheme, .light)), "\(name) — light")
            #expect(renders(PaywallView(model: make()).environment(\.colorScheme, .dark)), "\(name) — dark")
            #expect(renders(PaywallView(model: make()).environment(\.dynamicTypeSize, .accessibility5)), "\(name) — AX5")
        }
    }
}
