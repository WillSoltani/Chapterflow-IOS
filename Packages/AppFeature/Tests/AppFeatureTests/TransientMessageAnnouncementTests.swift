import DesignSystem
import Foundation
import SwiftUI
import Testing
@testable import AppFeature

#if canImport(AppKit)
import AppKit

// CL-059, target C: the capture receipt — the banner that fades after five
// seconds — is announced once, with the sentence the banner shows, when it
// appears. Driven through the production mount (`capturesSurface(model:)`) on
// a real `AppModel`, with a spy announcer in the environment.

@MainActor
private final class ReceiptProbe {
    var hostAppeared = false
    var posted: [CFAnnouncement] = []
}

@MainActor
@Suite("CL-059 — the capture receipt is announced")
struct TransientMessageAnnouncementTests {

    private func summary(imported: Int, held: Int = 0) -> CaptureImportSummary {
        var summary = CaptureImportSummary()
        summary.importedCount = imported
        summary.quarantinedRowCount = held
        return summary
    }

    @Test("the capture receipt is announced once, with the banner's own sentence")
    func captureReceiptIsAnnounced() async throws {
        _ = NSApplication.shared
        let model = makeTestAppModel()
        let probe = ReceiptProbe()
        let view = Color.clear
            .frame(width: 390, height: 400)
            .capturesSurface(model: model)
            .environment(\.cfAnnouncer, CFAnnouncer { probe.posted.append($0) })
            .transaction { $0.disablesAnimations = true }
            .onAppear { probe.hostAppeared = true }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 390, height: 844), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        func driveLayout(maxPasses: Int, until observed: () -> Bool = { false }) async throws {
            for _ in 0..<maxPasses {
                // Pull the SwiftUI graph through layout even when AppKit has
                // not scheduled this window for display on the shared run loop.
                _ = host.fittingSize
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if observed() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        try await driveLayout(maxPasses: 25) { probe.hostAppeared }
        try #require(probe.hostAppeared, "the idle host has to appear before the receipt is shown")
        #expect(probe.posted.isEmpty, "no banner is up, so nothing may be announced")

        model.captureImport = summary(imported: 2)
        model.showCaptureBanner = true
        try await driveLayout(maxPasses: 50) { !probe.posted.isEmpty }
        #expect(model.showCaptureBanner, "the receipt must still be presented")
        #expect(probe.posted == [CFAnnouncement("2 captures saved to ChapterFlow")])

        // Re-rendering the banner does not announce it again.
        model.captureImport = summary(imported: 2)
        try await driveLayout(maxPasses: 25)
        #expect(probe.posted.count == 1)
    }

    @Test("the timed receipt speaks the confirmed count, and persistent banners stay available on screen")
    func receiptAnnouncementMatchesTheBanner() {
        #expect(CapturedItemsView.receiptAnnouncement(for: summary(imported: 1)) == "1 capture saved to ChapterFlow")
        #expect(CapturedItemsView.receiptAnnouncement(for: summary(imported: 2)) == "2 captures saved to ChapterFlow")
        #expect(CapturedItemsView.receiptAnnouncement(for: summary(imported: 1, held: 2)) == nil)
        #expect(CapturedItemsView.receiptAnnouncement(for: summary(imported: 0, held: 1)) == nil)
        var unreachable = CaptureImportSummary()
        unreachable.sharedStorageIsUnavailable = true
        #expect(CapturedItemsView.receiptAnnouncement(for: unreachable) == nil)
    }
}
#endif
