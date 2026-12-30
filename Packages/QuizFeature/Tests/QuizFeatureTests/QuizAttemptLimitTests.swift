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

private let progress = BookProgress(
    currentChapterNumber: 1,
    unlockedThroughChapterNumber: 1,
    completedChapters: [],
    bestScoreByChapter: [:],
    preferredVariant: nil,
    progressRev: 1
)

@Suite("Quiz hourly attempt limit")
@MainActor
struct QuizAttemptLimitTests {

    private static let limitMessageWithoutSave = "You've tried this quiz several times in the last hour. "
        + "Please try again in about an hour."
    private static let limitMessage = limitMessageWithoutSave + " Your answers are saved."
    private static let refusedAt = Date(timeIntervalSince1970: 1_000_000)

    private func refusedModel(
        code: String,
        clock: ManualClock = ManualClock(refusedAt)
    ) async -> (QuizModel, FakeQuizRepository) {
        let repository = FakeQuizRepository(quiz: QuizResponse(quiz: readySession, progress: progress))
        await repository.setSubmitError(refusal(code: code))
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository, now: clock.read)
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
            submitRefused: model.submitRefused,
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

    // The quiz GET does not report the hourly limit, so a `ready` answer opens
    // Submit but says nothing about the wait.
    @Test("a refresh the server answered offers Submit again and keeps the notice for the hour")
    func refreshOffersSubmit() async {
        let clock = ManualClock(Self.refusedAt)
        let (model, repository) = await refusedModel(code: "attempt_rate_limited", clock: clock)
        await repository.setRestoredAnswers(["q-1": "q-1-b"])

        await model.load()
        #expect(action(model) == .submit)
        #expect(model.submissionMessage == Self.limitMessage)

        model.selectAnswer("q-1-a", for: "q-1")
        #expect(model.submissionMessage == Self.limitMessage, "a changed answer does not end the wait")
        await model.waitForDraftSave()

        clock.set(Self.refusedAt.addingTimeInterval(3600))
        await model.load()
        #expect(action(model) == .submit)
        #expect(model.submissionMessage == nil, "the hour is over")
    }

    @Test("a refresh that never reached the server keeps the notice and the Refresh action")
    func unconfirmedRefreshKeepsTheLimit() async {
        let (model, repository) = await refusedModel(code: "attempt_rate_limited")
        await repository.setRestoredAnswers(["q-1": "q-1-b"])

        // The request fails and nothing is cached, then the cache answers.
        await repository.setForcedError(.offline)
        await model.load()
        await repository.setForcedError(nil)
        await repository.setLoadIsServerConfirmed(false)
        await model.load()

        #expect(model.phase == .active)
        #expect(model.submissionMessage == Self.limitMessage)
        #expect(action(model) == .refresh)
    }

    @Test("a refresh that finds the chapter passed drops the notice")
    func passedRefreshDropsTheNotice() async {
        let (model, repository) = await refusedModel(code: "attempt_rate_limited")
        await repository.setQuiz(QuizResponse(
            quiz: QuizClientSession(
                sessionId: nil,
                attemptNumber: 5,
                nextAttemptNumber: nil,
                status: .passed,
                questions: [question],
                passingScorePercent: 80,
                bookId: "b-test",
                chapterNumber: 1,
                tone: nil
            ),
            progress: progress
        ))

        await model.load()

        #expect(model.serverRecordedAttempt == .passed)
        #expect(model.submissionMessage == nil)
    }

    @Test("the notice stops saying the answers are saved when a later save fails")
    func failedSaveDropsTheSavedClaim() async {
        let (model, repository) = await refusedModel(code: "attempt_rate_limited")
        await repository.setDraftError(.storageUnavailable)

        model.selectAnswer("q-1-a", for: "q-1")
        await model.waitForDraftSave()
        #expect(model.submissionMessage == Self.limitMessageWithoutSave)

        await repository.setDraftError(nil)
        model.selectAnswer("q-1-b", for: "q-1")
        await model.waitForDraftSave()
        #expect(model.submissionMessage == Self.limitMessage)
    }

    @Test("a cooldown refusal is unchanged: today's words and a live Submit")
    func cooldownIsUnchanged() async {
        let (model, _) = await refusedModel(code: "attempt_cooldown")

        #expect(model.submissionMessage == "You're going a little fast. Please try again in a moment.")
        #expect(action(model) == .submit)
    }
}

// The quiz GET and the submit route both run the free-book check
// (`_lib/ensure-book-started.ts:179-186`) when a Free account has not unlocked the
// book, which includes a book started on a Pro plan that has ended.
@Suite("Quiz refused by the free-book check")
@MainActor
struct QuizFreeBookRefusalTests {

    private nonisolated static let refusals: [AppError] = [
        ErrorMapper.map(
            status: 429,
            data: Data(#"{"error":{"code":"free_access_review_required","message":"browser"}}"#.utf8),
            retryAfter: nil
        ),
        ErrorMapper.map(
            status: 403,
            data: Data(#"{"error":{"code":"email_verification_required","message":"browser"}}"#.utf8),
            retryAfter: nil
        ),
    ]

    private func action(_ model: QuizModel) -> QuizView.PrimaryAction {
        QuizView.primaryAction(
            recorded: model.serverRecordedAttempt,
            unlockConfirmed: model.serverConfirmedUnlockedNextChapter,
            requiresServerRefresh: model.requiresServerRefresh,
            isOnline: model.isOnline
        )
    }

    @Test("a refused load shows the reviewed text and is not one to try again", arguments: refusals)
    func refusedLoad(_ refusal: AppError) async throws {
        let expected = try #require(UserFacingError.mapping(refusal))
        let repository = FakeQuizRepository(quiz: QuizResponse(quiz: readySession, progress: progress), error: refusal)
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)

        await model.load()
        #expect(model.phase == .error(expected.message))
        #expect(model.freeBookRefusal == expected, "the screen offers support in place of Try Again")

        await repository.setForcedError(.offline)
        await model.load()
        #expect(model.freeBookRefusal == nil, "a dropped connection is one to try again")
    }

    @Test("a refused submit shows the reviewed text and offers Refresh until the server answers", arguments: refusals)
    func refusedSubmit(_ refusal: AppError) async throws {
        let expected = try #require(UserFacingError.mapping(refusal))
        let repository = FakeQuizRepository(
            quiz: QuizResponse(quiz: readySession, progress: progress),
            restoredAnswers: ["q-1": "q-1-b"]
        )
        await repository.setSubmitError(refusal)
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)
        await model.load()
        await model.submit()

        #expect(model.phase == .active)
        #expect(model.submissionMessage == expected.message)
        #expect(action(model) == .refresh)
        #expect(!model.submissionIsUnverified, "the server refused the try before grading it")

        await repository.setLoadIsServerConfirmed(false)
        await model.load()
        #expect(model.submissionMessage == expected.message, "the cache says nothing about the check")
        #expect(action(model) == .refresh)

        // The GET runs the same check, so its answer proves the check passed.
        await repository.setLoadIsServerConfirmed(true)
        await model.load()
        #expect(model.submissionMessage == nil)
        #expect(action(model) == .submit)
    }
}
