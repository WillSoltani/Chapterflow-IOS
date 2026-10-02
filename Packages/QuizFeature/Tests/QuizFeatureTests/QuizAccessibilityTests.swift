import Testing
import SwiftUI
import Models
@testable import QuizFeature

/// Regression guard: verifies that every `DisplayState` case that drives
/// `QuizChoiceButton`'s spoken label is present and exhaustively handled.
/// If any case is removed or renamed, this file fails to compile.
@MainActor
@Suite("Quiz Accessibility")
struct QuizAccessibilityTests {

    @Test("DisplayState has all five VoiceOver label states")
    func displayStateCoverage() {
        func describe(_ state: QuizChoiceButton.DisplayState) -> String {
            switch state {
            case .idle:              return "idle"
            case .selected:          return "selected"
            case .correct:           return "correct"
            case .incorrectSelected: return "incorrectSelected"
            case .reviewDistractor:  return "reviewDistractor"
            }
        }
        #expect(describe(.idle) == "idle")
        #expect(describe(.selected) == "selected")
        #expect(describe(.correct) == "correct")
        #expect(describe(.incorrectSelected) == "incorrectSelected")
        #expect(describe(.reviewDistractor) == "reviewDistractor")
    }

    // MARK: - REVIEWROWS (CL-164)

    private static let question = QuizQuestion(
        questionId: "q-1",
        prompt: "Which?",
        choices: [
            QuizChoice(choiceId: "a", text: "Alpha"),
            QuizChoice(choiceId: "b", text: "Bravo"),
            QuizChoice(choiceId: "c", text: "Charlie"),
        ]
    )

    private static func states(
        selected: String?,
        result: QuizQuestionResult?
    ) -> [QuizChoiceButton.DisplayState] {
        question.choices.map {
            QuizQuestionCard.displayState(for: $0, selectedChoiceId: selected, questionResult: result)
        }
    }

    @Test("review-mode rows are neither tappable nor buttons")
    func reviewModeRowsAreNeitherTappableNorButtons() {
        // The user picked Bravo; the server says Alpha was right.
        let wrong = QuizQuestionResult(questionId: "q-1", selectedChoiceId: "b", correctChoiceId: "a", isCorrect: false)
        let right = QuizQuestionResult(questionId: "q-1", selectedChoiceId: "a", correctChoiceId: "a", isCorrect: true)

        let afterWrong = Self.states(selected: "b", result: wrong)
        #expect(afterWrong == [.correct, .incorrectSelected, .reviewDistractor])
        let afterRight = Self.states(selected: "a", result: right)
        #expect(afterRight == [.correct, .reviewDistractor, .reviewDistractor])

        for state in afterWrong + afterRight {
            #expect(QuizChoiceButton.isInteractive(state) == false, "\(state) must be disabled in review mode")
            #expect(!QuizChoiceButton.presentedTraits(for: state).contains(.isButton), "\(state) must not be a button")
        }

        // Correct and incorrect-selected rows speak their state; a distractor
        // speaks only its text, with no "selected" claim.
        #expect(QuizChoiceButton.spokenLabel(choiceText: "Alpha", state: .correct) == "Alpha, correct answer")
        #expect(QuizChoiceButton.spokenLabel(choiceText: "Bravo", state: .incorrectSelected) == "Bravo, your answer, incorrect")
        let distractor = QuizChoiceButton.spokenLabel(choiceText: "Charlie", state: .reviewDistractor)
        #expect(distractor == "Charlie")
        #expect(!distractor.lowercased().contains("selected"))

        // Active mode is unchanged: every row is a button, the pick is selected.
        let active = Self.states(selected: "b", result: nil)
        #expect(active == [.idle, .selected, .idle])
        for state in active {
            #expect(QuizChoiceButton.isInteractive(state))
            #expect(QuizChoiceButton.presentedTraits(for: state).contains(.isButton))
        }
        #expect(QuizChoiceButton.presentedTraits(for: .selected).contains(.isSelected))
        #expect(!QuizChoiceButton.presentedTraits(for: .idle).contains(.isSelected))
    }

    @Test("the selection indicator grows with Dynamic Type")
    func selectionIndicatorGrowsWithDynamicType() throws {
        func renderedSize(_ state: QuizChoiceButton.DisplayState, _ size: DynamicTypeSize) throws -> CGSize {
            let renderer = ImageRenderer(
                content: QuizChoiceIndicator(state: state).environment(\.dynamicTypeSize, size)
            )
            renderer.scale = 1
            #if canImport(AppKit)
            return try #require(renderer.nsImage).size
            #else
            return try #require(renderer.uiImage).size
            #endif
        }

        let all: [QuizChoiceButton.DisplayState] = [.idle, .selected, .correct, .incorrectSelected, .reviewDistractor]
        for state in all {
            let large = try renderedSize(state, .large)
            let ax5 = try renderedSize(state, .accessibility5)
            #expect(large.width == 24 && large.height == 24, "the default size keeps the 24 pt mark (\(state))")
            #expect(ax5.width > large.width && ax5.height > large.height, "AX5 must render larger than .large (\(state))")
        }

        // Monotonic with the .body ramp; the glyph is a fixed share of the side.
        let sides = DynamicTypeSize.allCases.map(QuizChoiceButton.indicatorSide(for:))
        #expect(sides == sides.sorted())
        #expect(QuizChoiceButton.glyphRatio > 0 && QuizChoiceButton.glyphRatio < 1)
    }

    @Test("no fixed 11 pt glyph or fixed 24 pt frame remains in the choice button")
    func noFixedIndicatorMetrics() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/QuizFeature/Views/Components/QuizChoiceButton.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        #expect(!source.contains(".system(size: 11"))
        #expect(!source.contains("frame(width: 24, height: 24)"))
    }
}
