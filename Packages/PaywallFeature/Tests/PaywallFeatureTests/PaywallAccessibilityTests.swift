import DesignSystem
import SwiftUI
import Testing
@testable import PaywallFeature

#if canImport(AppKit)
import AppKit

// Target L (CL-133, CL-059): the footer's Restore Purchases and Redeem Offer
// Code measure at least 44x44 pt in the rendered paywall, and a completed
// purchase is announced exactly once — only when the server confirmed Pro
// (`.success`), never for a pending, cancelled or failed purchase.

@MainActor
private final class PaywallProbe {
    var regions: [CGSize] = []
    var posted: [CFAnnouncement] = []
}

/// The production paywall, laid out in a window so its `onChange` runs as on a
/// device, with a spy announcer and the tap-target regions it reports.
@MainActor
private final class HostedPaywall {
    let probe: PaywallProbe
    let model: PaywallModel
    private let window: NSWindow
    private let host: NSView

    init(size: DynamicTypeSize = .large) {
        _ = NSApplication.shared
        let model = previewPaywallModel(status: .notSubscribed, products: previewSampleProducts)
        self.model = model
        let probe = PaywallProbe()
        self.probe = probe
        let view = PaywallView(model: model)
            .environment(\.cfAnnouncer, CFAnnouncer { probe.posted.append($0) })
            .dynamicTypeSize(size)
            .onPreferenceChange(CFTapTargetRegionsKey.self) { regions in
                MainActor.assumeIsolated { probe.regions = regions }
            }
        host = NSHostingView(rootView: view)
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 393, height: 852),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
    }

    func settle() async throws {
        for _ in 0..<25 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
    }
}

@MainActor
@Suite("Paywall — footer targets and the purchase announcement")
struct PaywallAccessibilityTests {

    @Test("Restore Purchases and Redeem Offer Code each measure at least 44x44 pt", arguments: [
        DynamicTypeSize.large, .accessibility5,
    ])
    func restoreAndRedeemMeetTheTouchMinimum(size: DynamicTypeSize) async throws {
        let paywall = HostedPaywall(size: size)
        defer { paywall.close() }
        try await paywall.settle()

        let regions = paywall.probe.regions
        #expect(regions.count == 2, "expected Restore and Redeem to report a tap target each, got \(regions)")
        for region in regions {
            #expect(region.width >= 44 && region.height >= 44, "a footer control measures \(region) pt at \(size)")
        }
    }

    @Test("a purchase is announced once, on success only — never pending, cancelled or failed")
    func purchaseSuccessIsAnnouncedOnlyOnSuccess() async throws {
        let paywall = HostedPaywall()
        defer { paywall.close() }
        try await paywall.settle()
        #expect(paywall.probe.posted.isEmpty)

        for state: PurchaseState in [.purchasing, .pendingApproval, .idle, .awaitingConfirmation, .failed("declined")] {
            paywall.model.purchaseState = state
            try await paywall.settle()
        }
        #expect(paywall.probe.posted.isEmpty, "a non-success purchase state was announced: \(paywall.probe.posted)")

        paywall.model.purchaseState = .success(productID: "com.chapterflow.ios.pro.annual")
        try await paywall.settle()
        #expect(paywall.probe.posted == [CFAnnouncement("Purchase successful. You're now a Pro member.")])
    }
}
#endif
