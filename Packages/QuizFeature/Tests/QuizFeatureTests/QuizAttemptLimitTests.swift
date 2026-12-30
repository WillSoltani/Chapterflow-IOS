import CoreKit
import Foundation
import Models
@testable import Networking
@testable import QuizFeature
import Testing

// The server refuses a sixth try of one chapter quiz inside a sliding hour with 429
// `attempt_rate_limited` (`_lib/quiz-submit-service.ts:409-424`). Submitting again in
// a moment can only be refused again, so the screen must not offer it.

private func refusal(code: String) -> AppError {
    ErrorMapper.map(
        status: 429,
        data: Data(#"{"error":{"code":"\#(code)","message":"Please wait.","requestId":"req-1"}}"#.utf8),
        retryAfter: nil
    )
}

private let question = QuizQuestion(
    questionId: "q-1",
    prompt: "Prompt",
    choices: [QuizChoice(choiceId: "q-1-a", text: "A"), QuizChoice(choiceId: "q-1-b", text: "B")]
)

private let readySession = QuizClientSession(
    sessionId: nil,
    attemptNumber: 6,
    nextAttemptNumber: 6,
    status: .ready,
    questions: [question],
    passingScorePercent: 80,
    bookId: "b-test",
    chapterNumber: 1,
    tone: nil
)

@Suite("Quiz hourly attempt limit")
@MainActor
struct QuizAttemptLimitTests {

    private static let limitMessage = "You've tried this quiz several times in the last hour. "
        + "Please try again in about an hour. Your answers are saved."

    private func refusedModel(code: String) async -> (QuizModel, FakeQuizRepository) {
        let repository = FakeQuizRepository(quiz: QuizResponse(quiz: readySession, progress: BookProgress(
            currentChapterNumber: 1,
            unlockedThroughChapterNumber: 1,
            completedChapters: [],
            bestScoreByChapter: [:],
            preferredVariant: nil,
            progressRev: 1
        )))
        await repository.setSubmitError(refusal(code: code))
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)
        await model.load()
        model.selectAnswer("q-1-b", for: "q-1")
        await model.waitForDraftSave()
        await model.submit()
        return (model, repository)
    }

    private func action(_ model: QuizModel) -> QuizView.PrimaryAction {
        QuizView.primaryAction(
            recorded: model.serverRecordedAttempt,
            unlockConfirmed: model.serverConfirmedUnlockedNextChapter,
            requiresServerRefresh: model.requiresServerRefresh,
            isOnline: model.isOnline
        )
    }

    @Test("the refusal names the hour, keeps the answers and does not offer Submit again")
    func refusalNamesTheHour() async {
        let (model, _) = await refusedModel(code: "attempt_rate_limited")

        #expect(model.phase == .active)
        #expect(model.submissionMessage == Self.limitMessage)
        #expect(model.selectedAnswers == ["q-1": "q-1-b"])
        #expect(model.draftState == .saved)
        #expect(!model.submissionIsUnverified, "the server refused the try before grading it")
        #expect(action(model) == .refresh)
        #expect(QuizView.refreshRequiredMessage(
            isOnline: true,
            unverified: model.submissionIsUnverified,
            attemptLimitReached: model.attemptLimitReached,
            recorded: model.serverRecordedAttempt,
            sessionStatus: model.session?.status
        ) == "Refresh this quiz when you're ready to try again.")
    }

    @Test("changing an answer keeps the notice, because it does not end the wait")
    func changingAnAnswerKeepsTheNotice() async {
        let (model, _) = await refusedModel(code: "attempt_rate_limited")

        model.selectAnswer("q-1-a", for: "q-1")

        #expect(model.submissionMessage == Self.limitMessage)
        #expect(action(model) == .refresh)
    }

    @Test("a refresh offers Submit again")
    func refreshOffersSubmit() async {
        let (model, _) = await refusedModel(code: "attempt_rate_limited")

        await model.load()

        #expect(model.submissionMessage == nil)
        #expect(action(model) == .submit)
    }

    @Test("a cooldown refusal is unchanged: today's words and a live Submit")
    func cooldownIsUnchanged() async {
        let (model, _) = await refusedModel(code: "attempt_cooldown")

        #expect(model.submissionMessage == "You're going a little fast. Please try again in a moment.")
        #expect(action(model) == .submit)
    }
}
