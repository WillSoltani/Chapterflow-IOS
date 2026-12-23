import CoreGraphics
import Models
import SwiftUI
import Testing
@testable import QuizFeature

/// The quiz page is flat: a surface on it has its own colour and nothing behind it
/// shows through. How far a card stands out from the page cannot be read here: the
/// macOS palette, which this suite draws with, gives both the same colour.
@MainActor
@Suite("Quiz — surfaces", .serialized)
struct QuizSurfaceTests {
    nonisolated static let schemes: [ColorScheme] = [.light, .dark]

    @Test("a question card is opaque", arguments: schemes)
    func questionCard(scheme: ColorScheme) throws {
        let card = QuizQuestionCard(
            index: 0, total: 1, question: Self.question, selectedChoiceId: "a", questionResult: nil, onSelect: { _ in }
        )
        try expectOpaque(card, in: scheme)
    }

    @Test("a graded question card is opaque", arguments: schemes)
    func gradedCard(scheme: ColorScheme) throws {
        let result = QuizQuestionResult(questionId: "q-1", selectedChoiceId: "b", correctChoiceId: "a", isCorrect: false)
        let card = QuizQuestionCard(
            index: 0, total: 1, question: Self.question, selectedChoiceId: "b", questionResult: result, onSelect: { _ in }
        )
        try expectOpaque(card, in: scheme)
    }

    @Test("the submit area is opaque", arguments: schemes)
    func submitArea(scheme: ColorScheme) throws {
        let area = QuizSubmitArea {
            Text("1 of 5 answered").frame(maxWidth: .infinity).padding()
        }
        try expectOpaque(area, in: scheme)
    }

    @Test("a disabled action keeps the shape of a button", arguments: schemes)
    func disabledAction(scheme: ColorScheme) throws {
        // Left of the label, inside the button.
        let button = try Self.pixels(
            of: Button("Submit Quiz") {}.buttonStyle(QuizPrimaryButtonStyle()).disabled(true), on: QuizSurface.page, in: scheme
        )
        let fill = try Self.pixels(of: QuizPrimaryButtonStyle.disabledFill, on: QuizSurface.page, in: scheme)
        #expect(button.centreLeading == fill.centreLeading, "the fill is drawn at its full strength")
    }

    /// A graded row is disabled, which must not fade it: the row that was neither
    /// chosen nor right looks exactly as it did before the quiz was submitted.
    @Test("answers are as readable after grading as before", arguments: schemes)
    func gradedAnswersAreNotFaded(scheme: ColorScheme) throws {
        func row(_ state: QuizChoiceButton.DisplayState) throws -> Pixels {
            try Self.pixels(
                of: QuizChoiceButton(choice: Self.question.choices[0], state: state, onTap: {}), on: QuizSurface.card, in: scheme
            )
        }
        #expect(try row(.reviewDistractor) == row(.idle))
    }

    // MARK: - Rendering

    private static let question = QuizQuestion(
        questionId: "q-1", prompt: "Which?",
        choices: [QuizChoice(choiceId: "a", text: "Alpha"), QuizChoice(choiceId: "b", text: "Bravo")]
    )

    private struct Pixels: Equatable {
        let width: Int, height: Int
        let bytes: [UInt8]

        /// Eight points in from the leading edge, halfway down: on the surface, clear of its text.
        var centreLeading: [UInt8] {
            let start = ((height / 2) * width + 8) * 4
            return Array(bytes[start..<start + 4])
        }
    }

    private func expectOpaque(_ view: some View, in scheme: ColorScheme) throws {
        let onPage = try Self.pixels(of: view, on: QuizSurface.page, in: scheme).centreLeading
        #expect(try Self.pixels(of: view, on: .red, in: scheme).centreLeading == onPage)
        #expect(try Self.pixels(of: view, on: .blue, in: scheme).centreLeading == onPage)
    }

    private static func pixels(of view: some View, on page: Color, in scheme: ColorScheme) throws -> Pixels {
        let renderer = ImageRenderer(
            content: view.frame(width: 320).frame(minHeight: 40).background(page).environment(\.colorScheme, scheme)
        )
        let image = try #require(renderer.cgImage)
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Pixels(width: image.width, height: image.height, bytes: bytes)
    }
}
