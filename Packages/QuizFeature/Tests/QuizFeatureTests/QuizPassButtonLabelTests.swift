import Foundation
import Testing
@testable import QuizFeature

// V3-11, target D: label in name (WCAG 2.5.3). The quiz pass button shows
// "Continue", so a voice-control user says "Continue" — and its spoken name
// must begin with exactly that, then the state sentence.
//
// A SwiftUI accessibility label cannot be read from a hosted view on this macOS
// lane (the hosting view exposes no accessibility children to an in-process
// test), so each half reads the two strings the view itself uses: the visible
// title from the button's `Label(...)` in the source, and the spoken name from
// the function or property the button's `.accessibilityLabel` reads.

@Suite("V3-11 — the quiz pass button's spoken name begins with its visible text")
struct QuizPassButtonLabelTests {

    private static let views = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/QuizFeature/Views")

    private static func source(_ name: String) throws -> String {
        try String(contentsOf: views.appendingPathComponent(name), encoding: .utf8)
    }

    /// The first string literal after `marker` in `text`, after `from`.
    private static func literal(after marker: String, in text: Substring) throws -> String {
        let start = try #require(text.range(of: marker), "no `\(marker)`")
        let rest = text[start.upperBound...]
        let open = try #require(rest.firstIndex(of: "\""))
        let afterOpen = rest.index(after: open)
        let close = try #require(rest[afterOpen...].firstIndex(of: "\""))
        return String(rest[afterOpen..<close])
    }

    /// Whether `spoken` begins with `visible` word for word: the visible text,
    /// then the end, a full stop or a space.
    private static func beginsWithVisibleText(_ spoken: String, _ visible: String) -> Bool {
        guard spoken.hasPrefix(visible) else { return false }
        let next = spoken.dropFirst(visible.count).first
        return next == nil || next == "." || next == " " || next == ","
    }

    @Test("both pass buttons are spoken starting with the word they show")
    func passButtonSpokenNameBeginsWithItsVisibleText() throws {
        // QuizResultView — the result screen's pass action.
        let result = try Self.source("QuizResultView.swift")
        let passStart = try #require(result.range(of: "private func passActions("), "passActions is gone")
        let passEnd = try #require(result.range(of: "// MARK:", range: passStart.upperBound..<result.endIndex))
        let passActions = result[passStart.lowerBound..<passEnd.lowerBound]
        let resultVisible = try Self.literal(after: "Label(", in: passActions)
        #expect(resultVisible == "Continue")
        #expect(
            passActions.contains(".accessibilityLabel(Text(Self.continueAccessibilityLabel(nextChapterExists: nextChapterExists)))"),
            "the pass button no longer reads its spoken name from continueAccessibilityLabel"
        )
        for nextChapterExists in [true, false] {
            let spoken = String(localized: QuizResultView.continueAccessibilityLabel(nextChapterExists: nextChapterExists))
            #expect(
                Self.beginsWithVisibleText(spoken, resultVisible),
                "QuizResultView shows \"\(resultVisible)\" but speaks \"\(spoken)\" (nextChapterExists: \(nextChapterExists))"
            )
        }

        // QuizView — the sticky primary action in its continue-unlocked identity.
        let quiz = try Self.source("QuizView.swift")
        let labelSwitch = try #require(quiz.range(of: "switch primaryAction {\n                    case .continueUnlocked:"))
        let quizVisible = try Self.literal(after: "Label(", in: quiz[labelSwitch.upperBound...])
        #expect(quizVisible == "Continue")
        let spokenStart = try #require(quiz.range(of: "private var submitAccessibilityLabel: String {"))
        let spokenCase = try #require(quiz.range(of: "case .continueUnlocked:", range: spokenStart.upperBound..<quiz.endIndex))
        let nextCase = try #require(quiz.range(of: "case .refresh:", range: spokenCase.upperBound..<quiz.endIndex))
        let continueCase = quiz[spokenCase.upperBound..<nextCase.lowerBound]
        #expect(continueCase.contains("return Self.continueUnlockedAccessibilityLabel(unlocked: unlocked)"))
        let unlocked = try Self.literal(after: "String(localized:", in: continueCase)
        let quizSpoken = QuizView.continueUnlockedAccessibilityLabel(unlocked: unlocked)
        #expect(
            Self.beginsWithVisibleText(quizSpoken, quizVisible),
            "QuizView shows \"\(quizVisible)\" but speaks \"\(quizSpoken)\""
        )
        #expect(quizSpoken.count > quizVisible.count + 2, "the state sentence after the visible text is gone")
        #expect(quizSpoken.contains("The server has already recorded a passing attempt for this chapter."))
        #expect(quizSpoken.contains("Next chapter unlocked!"))
    }
}
