import CoreKit
import DesignSystem
import Foundation
import SwiftUI
import Testing
@testable import SocialFeature

#if canImport(AppKit)
import AppKit
#endif

// V5-30, target M: AI feedback on a reflection is announced when it starts
// arriving and, at high priority with its row's spoken text, when it ends
// incomplete — once each, never per token, and not at all for idle or a
// complete answer. The retry button is named by its visible words.
//
// Every expected sentence is read from the copy the phase renders
// (`ReflectionFeedbackCopy`), never written here as a literal, so a reworded
// copy (W7-DESIGN-TOKENS, V5-24) keeps this test true.

@MainActor
private final class FeedbackProbe {
    var posted: [CFAnnouncement] = []
}

@MainActor
@Suite("V5-30 — reflection feedback announcements and the retry name")
struct ReflectionFeedbackAnnouncementTests {

    private static let target = ReflectionFeedbackTarget(
        exampleId: "ex-cue-2",
        text: "I want to try habit stacking: link my new reading habit to my morning coffee."
    )

    private static func makeModel() -> ReflectionFeedbackModel {
        let namespace = "test-reflection-feedback-\(UUID().uuidString)"
        let consent = AIProcessingConsent(suiteName: "com.chapterflow.tests.\(namespace)")
        consent.grant(forAccount: namespace)
        return ReflectionFeedbackModel(
            repository: FakeReflectionFeedbackRepository(consentNamespace: namespace, answers: []),
            bookId: "atomic-habits",
            chapterN: 3,
            consent: consent
        )
    }

    #if canImport(AppKit)
    /// The production section, laid out in a window so its `onChange` runs.
    private static func host(_ model: ReflectionFeedbackModel, probe: FeedbackProbe) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let view = ReflectionFeedbackSection(model: model, target: target)
            .frame(width: 360)
            .environment(\.cfAnnouncer, CFAnnouncer { probe.posted.append($0) })
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 390, height: 600), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        return (window, host)
    }

    private static func settle(_ host: NSView) async throws {
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("three tokens then a cut stream give exactly two announcements: arriving, then incomplete (high)")
    func arrivingAndIncompleteAreEachAnnouncedOnce() async throws {
        let model = Self.makeModel()
        let probe = FeedbackProbe()
        let (window, host) = Self.host(model, probe: probe)
        defer { window.orderOut(nil); window.contentView = nil }

        try await Self.settle(host)
        #expect(probe.posted.isEmpty, "idle announces nothing")

        var partial = ""
        for token in ["Pairing ", "reading with ", "coffee"] {
            partial += token
            model.previewPhase(.streaming(partial: partial), for: Self.target)
            try await Self.settle(host)
        }
        let error = UserFacingError(category: .serviceUnavailable)
        model.previewPhase(.incomplete(partial: partial, error: error), for: Self.target)
        try await Self.settle(host)

        #expect(probe.posted == [
            CFAnnouncement(ReflectionFeedbackCopy.arriving),
            CFAnnouncement(ReflectionFeedbackCopy.incompleteAccessibility(partial: partial, error: error), priority: .high),
        ])
    }

    @Test("a complete answer adds no announcement after arriving")
    func aCompletionIsNotAnnounced() async throws {
        let model = Self.makeModel()
        let probe = FeedbackProbe()
        let (window, host) = Self.host(model, probe: probe)
        defer { window.orderOut(nil); window.contentView = nil }

        try await Self.settle(host)
        model.previewPhase(.streaming(partial: "Pairing"), for: Self.target)
        try await Self.settle(host)
        model.previewPhase(.streaming(partial: "Pairing reading"), for: Self.target)
        try await Self.settle(host)
        model.previewPhase(.complete(text: "Pairing reading with coffee works."), for: Self.target)
        try await Self.settle(host)

        #expect(probe.posted == [CFAnnouncement(ReflectionFeedbackCopy.arriving)])
    }
    #endif

    @Test("the retry button is named by its visible words; the longer phrase is its hint")
    func retryIsNamedByItsVisibleText() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SocialFeature/Views/Reflections")
        let source = try String(contentsOf: views.appendingPathComponent("ReflectionsView.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "Button(ReflectionFeedbackCopy.retry)"), "the retry button is gone")
        let end = try #require(
            source.range(of: ".accessibilityIdentifier(\"reflection.feedback.retry\")", range: start.upperBound..<source.endIndex)
        )
        let chain = source[start.lowerBound..<end.upperBound]

        #expect(ReflectionFeedbackCopy.retry == String(localized: "Try again"))
        #expect(
            !chain.contains(".accessibilityLabel(ReflectionFeedbackCopy.retryAccessibility)"),
            "the retry button is spoken as \"\(ReflectionFeedbackCopy.retryAccessibility)\" while it shows \"\(ReflectionFeedbackCopy.retry)\" (WCAG 2.5.3)"
        )
        let labels = chain.components(separatedBy: ".accessibilityLabel(").dropFirst()
        for label in labels {
            #expect(label.hasPrefix("ReflectionFeedbackCopy.retry)"), "the retry button carries a label other than its visible text")
        }
        #expect(
            chain.contains(".accessibilityHint(ReflectionFeedbackCopy.retryAccessibility)"),
            "the longer phrase should stay as the hint"
        )
    }
}
