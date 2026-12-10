import Testing
import Foundation
@testable import QuizFeature

// QUIZ-CONT (W3-READER-LOOP Integration note 4): the server unlocks N + 1 even
// past the last chapter, so an unlock alone never proves a next chapter exists.
// The pass button and the result summary may promise the next chapter only when
// the host's manifest lists one.

@Suite("Quiz pass Continue names the next chapter only when one exists (QUIZ-CONT)")
struct QuizContinueLabelTests {

    @Test("Continue speaks 'Continue to the next chapter' only when a next chapter exists")
    func continueLabelFollowsTheManifest() {
        let next = String(localized: QuizResultView.continueAccessibilityLabel(nextChapterExists: true))
        let last = String(localized: QuizResultView.continueAccessibilityLabel(nextChapterExists: false))
        #expect(next == "Continue to the next chapter")
        #expect(last == "Continue. Closes the quiz.")
    }

    @Test("the result claims 'Next chapter unlocked' only for a pass that unlocked a chapter the manifest lists")
    func unlockClaimNeedsAListedNextChapter() {
        #expect(QuizResultView.claimsNextChapterUnlocked(passed: true, unlocked: true, nextChapterExists: true))
        #expect(!QuizResultView.claimsNextChapterUnlocked(passed: true, unlocked: true, nextChapterExists: false))
        #expect(!QuizResultView.claimsNextChapterUnlocked(passed: true, unlocked: false, nextChapterExists: true))
        #expect(!QuizResultView.claimsNextChapterUnlocked(passed: false, unlocked: true, nextChapterExists: true))
    }

    @Test("QuizView hands its nextChapterExists to the result view, and both default to true")
    func quizViewPassesTheFlagThrough() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/QuizFeature/Views")
        let quiz = try String(contentsOf: views.appendingPathComponent("QuizView.swift"), encoding: .utf8)
        let result = try String(contentsOf: views.appendingPathComponent("QuizResultView.swift"), encoding: .utf8)
        let construction = try #require(quiz.range(of: "QuizResultView("))
        let end = try #require(quiz.range(of: "case .error", range: construction.upperBound..<quiz.endIndex))
        let arguments = quiz[construction.upperBound..<end.lowerBound]
        #expect(arguments.contains("nextChapterExists: nextChapterExists"), "QuizView drops the host's flag")
        #expect(quiz.contains("nextChapterExists: Bool = true"))
        #expect(result.contains("nextChapterExists: Bool = true"))
        #expect(
            result.contains(".accessibilityLabel(Text(Self.continueAccessibilityLabel(nextChapterExists: nextChapterExists)))"),
            "the pass button no longer reads its label from the flag"
        )
    }
}
