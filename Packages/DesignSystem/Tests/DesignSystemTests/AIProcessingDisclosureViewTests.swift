import Foundation
import SwiftUI
import Testing
@testable import DesignSystem

/// The shared AI-processing disclosure (NL-app-store-submission-07, W2-AI-ASK
/// invariants 17 and 21).
@MainActor
@Suite("AIProcessingDisclosureView")
struct AIProcessingDisclosureViewTests {

    /// The view's own source, read from the package (the copy is fixed literals).
    private static func source() throws -> String {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = tests
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/DesignSystem/Components/AIProcessingDisclosureView.swift")
        return try String(contentsOf: file, encoding: .utf8)
    }

    @Test("the privacy link is the OD-21 URL, never chapterflow.ca/legal/privacy")
    func privacyLinkIsTheOD21URL() throws {
        let url = try #require(AIProcessingDisclosureView.privacyPolicyURL)
        #expect(url.absoluteString == "https://app.chapterflow.ca/privacy")
        let source = try Self.source()
        #expect(!source.contains("chapterflow.ca/legal/privacy"))
        // Exactly one place names the URL.
        #expect(source.components(separatedBy: "https://app.chapterflow.ca/privacy").count == 2)
    }

    /// One agreement unlocks three features, so the sheet names all three and
    /// what each sends, whichever of them presents it.
    @Test("the copy names Anthropic, everything the agreement covers, says answers can be wrong, and offers Agree and Not now")
    func copyDisclosesProcessorAndData() throws {
        let source = try Self.source()
        for phrase in [
            "Before you use AI features",
            "Some features use Anthropic, an AI company. ChapterFlow sends text to Anthropic only when you:",
            "Ask about a book: your question, your recent questions and answers about it, and the book and chapter",
            "Ask for feedback on a reflection: the reflection",
            "Submit a scenario: the scenario, with its book and chapter",
            "Answers and feedback are AI-generated and can be wrong.",
            "Read the Privacy Policy",
            "Text(\"Agree\")",
            "Text(\"Not now\")",
        ] {
            #expect(source.contains(phrase), "missing: \(phrase)")
        }
        // Not worded for Ask alone: the scenario screen presents this sheet too, and
        // the agreement also allows reflection feedback.
        #expect(!source.contains("Before you ask"))
        #expect(!source.contains("To answer, ChapterFlow sends"))
    }

    /// The container's identifier must not overwrite the buttons' own: on a plain
    /// container SwiftUI pushes it onto every child, and the Agree and Not now
    /// buttons then read "ai-disclosure" (measured on iPhone 17 Pro / iOS 26.5).
    @Test("the disclosure is its own container element, so Agree and Not now keep their identifiers")
    func buttonsKeepTheirIdentifiers() throws {
        let source = try Self.source()
        #expect(source.contains(
            ".accessibilityElement(children: .contain)\n        .accessibilityIdentifier(\"ai-disclosure\")"
        ))
        #expect(source.contains(".accessibilityIdentifier(\"ai-disclosure-agree\")"))
        #expect(source.contains(".accessibilityIdentifier(\"ai-disclosure-not-now\")"))
    }

    @Test("renders at AX5 on the smallest phone, in light and dark", arguments: [ColorScheme.light, .dark])
    func rendersAtAccessibilitySizes(scheme: ColorScheme) {
        let view = AIProcessingDisclosureView(onAgree: {}, onNotNow: {})
            .environment(\.dynamicTypeSize, .accessibility5)
            .environment(\.colorScheme, scheme)
            .frame(width: 320, height: 568)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
#if canImport(AppKit)
        #expect(renderer.nsImage != nil)
#else
        #expect(renderer.uiImage != nil)
#endif
    }
}
