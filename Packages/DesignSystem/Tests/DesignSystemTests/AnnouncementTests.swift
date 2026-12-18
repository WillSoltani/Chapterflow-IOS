import Observation
import SwiftUI
import Testing
@testable import DesignSystem

#if canImport(AppKit)
import AppKit
#endif

// CL-059: the announcement seam, the dismissal policy and the queued-offline
// toast's announcement.
//
// Posting is observed through a spy announcer injected into the environment, so
// what is proved is that the site ASKED VoiceOver to speak, once, with the text
// on screen. A simulator runs no VoiceOver: whether it is heard is a device
// check (docs/ACCESSIBILITY-MATRIX.md, W9 checklist).

/// Records every announcement handed to it.
@MainActor
final class AnnouncementSpy {
    private(set) var posted: [CFAnnouncement] = []

    var announcer: CFAnnouncer {
        CFAnnouncer { [weak self] announcement in self?.posted.append(announcement) }
    }
}

@MainActor
@Observable
final class QueuedToastState {
    var isPresented = false
}

/// The production modifier, mounted the way `AppRootView` mounts it.
private struct QueuedToastHost: View {
    @Bindable var state: QueuedToastState
    let announcer: CFAnnouncer

    var body: some View {
        Color.clear
            .frame(width: 390, height: 300)
            .offlineQueuedToast(isPresented: $state.isPresented)
            .environment(\.cfAnnouncer, announcer)
    }
}

#if canImport(AppKit)
/// Lays `view` out in a window so `onAppear` / `onChange` run as on a device;
/// an image render would not run them.
@MainActor
final class AnnouncementHost<Content: View> {
    private let window: NSWindow
    private let host: NSHostingView<Content>

    init(_ view: Content) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: view)
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 390, height: 844),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
    }

    /// A few layout passes, so a change has been applied and its `onChange`
    /// has run before anything is read.
    func settle() async throws {
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
    }
}
#endif

@MainActor
@Suite("CL-059 — announcements and the dismissal policy")
struct AnnouncementTests {

    static let queuedText = "Saved offline — will sync when reconnected"

    // MARK: - Target A: the queued-offline toast

    #if canImport(AppKit)
    @Test("the queued-offline toast is announced once each time it appears, with the text it shows")
    func queuedOfflineToastIsAnnouncedOnce() async throws {
        let spy = AnnouncementSpy()
        let state = QueuedToastState()
        let host = AnnouncementHost(QueuedToastHost(state: state, announcer: spy.announcer))
        defer { host.close() }

        try await host.settle()
        #expect(spy.posted.isEmpty, "nothing is on screen yet, so nothing may be announced")

        state.isPresented = true
        try await host.settle()
        try await host.settle()
        #expect(spy.posted == [CFAnnouncement(Self.queuedText)])

        state.isPresented = false
        try await host.settle()
        #expect(spy.posted.count == 1, "taking the toast away announces nothing")

        state.isPresented = true
        try await host.settle()
        #expect(spy.posted == [CFAnnouncement(Self.queuedText), CFAnnouncement(Self.queuedText)])
    }
    #endif

    // MARK: - Target B: the dismissal policy

    @Test("an error stays on screen while VoiceOver runs, until Dismiss or a newer message")
    func anErrorStaysWhileVoiceOverRuns() {
        #expect(CFMessageDismissalPolicy.autoDismissDelay(base: .seconds(4), isError: true, voiceOverRunning: true) == nil)
        #expect(CFMessageDismissalPolicy.persists(isError: true, voiceOverRunning: true))

        var presenter = CFMessagePresenter()
        let error = CFTransientMessage(text: "Incorrect password", isError: true, spokenText: "Error: Incorrect password")
        let announced = presenter.sourceChanged(to: error, voiceOverRunning: true)
        #expect(announced == CFAnnouncement("Error: Incorrect password", priority: .high))
        #expect(presenter.displayed == error)
        #expect(!presenter.offersDismiss, "the site's own timer has not run yet")

        // The site's model clears its message on its 4 s timer.
        #expect(presenter.sourceChanged(to: nil, voiceOverRunning: true) == nil)
        #expect(presenter.displayed == error, "the error vanished while VoiceOver was running")
        #expect(presenter.offersDismiss, "a held error must offer its labelled Dismiss control")

        // A newer message replaces it and is announced.
        let newer = CFTransientMessage(text: "Code sent", isError: false)
        #expect(presenter.sourceChanged(to: newer, voiceOverRunning: true) == CFAnnouncement("Code sent"))
        #expect(presenter.displayed == newer)
        #expect(!presenter.offersDismiss)

        // Dismiss takes a held error away.
        _ = presenter.sourceChanged(to: error, voiceOverRunning: true)
        _ = presenter.sourceChanged(to: nil, voiceOverRunning: true)
        presenter.dismiss()
        #expect(presenter.displayed == nil)
        #expect(!presenter.offersDismiss)
    }

    @Test("every other message keeps its timing: info under VoiceOver and errors without it still leave")
    func anInfoMessageStillAutoDismisses() {
        #expect(CFMessageDismissalPolicy.autoDismissDelay(base: .seconds(4), isError: false, voiceOverRunning: true) == .seconds(4))
        #expect(CFMessageDismissalPolicy.autoDismissDelay(base: .seconds(4), isError: true, voiceOverRunning: false) == .seconds(4))
        #expect(CFMessageDismissalPolicy.autoDismissDelay(base: .seconds(2.5), isError: false, voiceOverRunning: false) == .seconds(2.5))

        var presenter = CFMessagePresenter()
        let info = CFTransientMessage(text: "Code sent", isError: false)
        #expect(presenter.sourceChanged(to: info, voiceOverRunning: true) == CFAnnouncement("Code sent"))
        _ = presenter.sourceChanged(to: nil, voiceOverRunning: true)
        #expect(presenter.displayed == nil, "an info message must still leave on its site's timer")

        let error = CFTransientMessage(text: "Incorrect password", isError: true)
        _ = presenter.sourceChanged(to: error, voiceOverRunning: false)
        _ = presenter.sourceChanged(to: nil, voiceOverRunning: false)
        #expect(presenter.displayed == nil, "without VoiceOver an error keeps its timing")
        #expect(!presenter.offersDismiss)
    }

    // MARK: - The seam

    @Test("the seam hands each announcement to its poster once, and never posts blank text")
    func theSeamPostsOnceAndRefusesBlankText() {
        let spy = AnnouncementSpy()
        spy.announcer.announce("Nudge sent successfully")
        spy.announcer.announce("Error: Network unavailable", priority: .high)
        spy.announcer.announce("   ")
        spy.announcer.announce("")
        #expect(spy.posted == [
            CFAnnouncement("Nudge sent successfully"),
            CFAnnouncement("Error: Network unavailable", priority: .high),
        ])
    }

    #if canImport(AppKit)
    @Test("cfAnnouncement announces once on appearing and once per new text, never for nil or a re-render")
    func theModifierAnnouncesOncePerMessage() async throws {
        let spy = AnnouncementSpy()
        let state = AnnouncedTextState()
        let host = AnnouncementHost(AnnouncedTextHost(state: state, announcer: spy.announcer))
        defer { host.close() }

        try await host.settle()
        #expect(spy.posted.isEmpty)
        state.text = "AI feedback is arriving…"
        try await host.settle()
        state.unrelated += 1
        try await host.settle()
        #expect(spy.posted == [CFAnnouncement("AI feedback is arriving…")])
        state.text = nil
        try await host.settle()
        state.text = "AI feedback incomplete"
        try await host.settle()
        #expect(spy.posted.map(\.text) == ["AI feedback is arriving…", "AI feedback incomplete"])
    }
    #endif
}

@MainActor
@Observable
final class AnnouncedTextState {
    var text: String?
    var unrelated = 0
}

private struct AnnouncedTextHost: View {
    let state: AnnouncedTextState
    let announcer: CFAnnouncer

    var body: some View {
        Text("\(state.unrelated)")
            .cfAnnouncement(state.text)
            .environment(\.cfAnnouncer, announcer)
    }
}
