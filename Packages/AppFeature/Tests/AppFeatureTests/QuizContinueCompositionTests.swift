import Foundation
import Testing

// QUIZ-CONT (W3-READER-LOOP Integration note 4, applied at INT-W3): the reader's
// quiz sheet tells QuizView whether the manifest lists a next chapter, so the
// pass button says "Close the quiz" on the last chapter instead of promising a
// chapter that does not exist (the server unlocks N + 1 past the last chapter).

@Suite("The reading flow's quiz sheet passes nextChapterExists from the manifest (QUIZ-CONT)")
struct QuizContinueCompositionTests {

    @Test("ReadingFlowView builds QuizView with nextChapterExists from nextChapterInManifest")
    func quizSheetPassesTheManifestFlag() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/AppFeature")
        let flow = try String(contentsOf: sources.appending(path: "ReadingFlowView.swift"), encoding: .utf8)
        let quiz = try #require(flow.range(of: "QuizView("), "ReadingFlowView no longer builds the quiz")
        let next = try #require(flow.range(of: "case .apply", range: quiz.upperBound..<flow.endIndex))
        let construction = flow[quiz.upperBound..<next.lowerBound]
        #expect(
            construction.contains("nextChapterExists: flow.nextChapterInManifest != nil"),
            "the quiz sheet no longer tells QuizView whether a next chapter exists"
        )
    }
}
