// Render-guard snapshot tests for the Quiz screens.
//
// Deterministic & hermetic: renders the real screens off-screen with
// `ImageRenderer` (fed by `QuizPreviewData` fakes — no network, no live clock)
// and asserts a non-empty bitmap. No reference image is committed, so it can't
// flake across renderer versions / CI hosts while still catching layout traps
// and crashes across the light / dark / Dynamic-Type / device-size matrix.
// See docs/VISUAL-QA.md.

import SwiftUI
import Testing
@testable import QuizFeature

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

// MARK: - Quiz

@MainActor
@Suite("Quiz — render guards")
struct QuizRenderGuardTests {

    @Test("QuizView renders across the matrix (active)")
    func activeMatrix() {
        assertMatrix("Quiz (active)") {
            QuizView(
                bookId: "b-atomic-habits",
                chapterNumber: 1,
                repository: QuizPreviewData.passRepo,
                onContinue: {}
            )
        }
    }

    @Test("QuizResultView renders the passed result")
    func passedMatrix() {
        assertMatrix("Quiz (passed)") {
            QuizResultView(model: QuizPreviewData.passedModel(), onContinue: {}, onRetry: {})
        }
    }

    @Test("QuizResultView renders the failed / cooldown result")
    func failedMatrix() {
        assertMatrix("Quiz (failed)") {
            QuizResultView(model: QuizPreviewData.failedModel(), onContinue: {}, onRetry: {})
        }
    }
}

// MARK: - Structure the package suites cannot observe by rendering

/// `.interactiveDismissDisabled` and `.safeAreaInset` change only what UIKit
/// does around the view, which an `ImageRenderer` cannot see; the XCUI journeys
/// (`QuizReviewHonestyJourneyTests`) prove their behaviour. These pins only stop
/// the modifiers from being removed or moved out of `QuizView`.
@Suite("Quiz — structural pins")
struct QuizViewStructureTests {

    private static func quizViewSource() throws -> String {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/QuizFeature/Views/QuizView.swift")
        return try String(contentsOf: file, encoding: .utf8)
    }

    @Test("the quiz refuses interactive dismissal while the server is grading")
    func dismissalIsLockedWhileSubmitting() throws {
        #expect(try Self.quizViewSource().contains(".interactiveDismissDisabled(model.phase == .submitting)"))
    }

    @Test("the submit area reserves its own height instead of a fixed 120 pt")
    func submitAreaIsASafeAreaInset() throws {
        let source = try Self.quizViewSource()
        #expect(!source.contains(".padding(.bottom, 120)"))
        #expect(!source.contains(".overlay(alignment: .bottom)"))
        #expect(source.contains(".safeAreaInset(edge: .bottom"))
    }
}

@MainActor
@Suite("Quiz — recorded attempt render guard")
struct QuizRecordedAttemptRenderTests {

    @Test("the recorded-attempt card renders across the matrix")
    func recordedCardMatrix() {
        assertMatrix("Quiz (recorded attempt)") {
            QuizRecordedAttemptCard(
                attempt: RecordedQuizAttempt(scorePercent: 50, correctAnswers: 1, totalQuestions: 2, passed: false)
            )
        }
    }
}
