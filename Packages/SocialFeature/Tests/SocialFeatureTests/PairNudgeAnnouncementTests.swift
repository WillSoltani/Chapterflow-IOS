import DesignSystem
import SwiftUI
import Testing
@testable import SocialFeature

#if canImport(AppKit)
import AppKit

// CL-059, target C: the partner-nudge confirmation ("Nudge sent!", gone after
// 2.5 s) is announced once, with the toast's spoken text, when the server
// accepted the nudge — and not when it refused it.

@MainActor
private final class NudgeProbe {
    var posted: [CFAnnouncement] = []
}

@MainActor
private func hostPairDetail(model: PairsModel, probe: NudgeProbe) -> (NSWindow, NSView) {
    _ = NSApplication.shared
    let view = PairDetailView(pair: .previewActive, model: model)
        .environment(\.cfAnnouncer, CFAnnouncer { probe.posted.append($0) })
    let host = NSHostingView(rootView: view)
    let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 390, height: 844), styleMask: [.titled], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFront(nil)
    return (window, host)
}

@MainActor
private func settle(_ host: NSView) async throws {
    for _ in 0..<25 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
@Suite("CL-059 — the nudge confirmation is announced")
struct PairNudgeAnnouncementTests {

    @Test("a confirmed nudge is announced once, with the toast's spoken text")
    func pairNudgeConfirmationIsAnnounced() async throws {
        let model = PairsModel(repository: FakeSocialRepository(pairs: [.previewActive]))
        let probe = NudgeProbe()
        let (window, host) = hostPairDetail(model: model, probe: probe)
        defer { window.orderOut(nil); window.contentView = nil }

        try await settle(host)
        #expect(probe.posted.isEmpty)

        await model.nudge(partnerId: ReadingPair.previewActive.partnerId)
        try await settle(host)
        try await settle(host)
        #expect(model.lastNudgedPartnerId == ReadingPair.previewActive.partnerId, "the fake did not accept the nudge")
        #expect(probe.posted == [CFAnnouncement("Nudge sent successfully")])
    }

    @Test("a refused nudge announces no confirmation")
    func aRefusedNudgeIsNotAnnounced() async throws {
        let model = PairsModel(repository: FakeSocialRepository(pairs: [.previewActive], error: .offline))
        let probe = NudgeProbe()
        let (window, host) = hostPairDetail(model: model, probe: probe)
        defer { window.orderOut(nil); window.contentView = nil }

        await model.nudge(partnerId: ReadingPair.previewActive.partnerId)
        try await settle(host)
        #expect(model.lastNudgedPartnerId == nil)
        #expect(probe.posted.isEmpty, "a refused nudge must never be confirmed: \(probe.posted)")
    }
}
#endif
