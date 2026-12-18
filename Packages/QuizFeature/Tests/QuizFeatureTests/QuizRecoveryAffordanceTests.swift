import Testing
import Foundation
@testable import QuizFeature
import Models
import CoreKit

// Every quiz state whose copy tells the user to refresh must actually offer a
// refresh, and the screen must never carry two contradictory instructions at
// once (AGENTS §3 "no unwired affordance", §15 "observable and recoverable").

// MARK: - Fixtures

private func recoveryQuestion(_ id: String) -> QuizQuestion {
    QuizQuestion(
        questionId: id,
        prompt: "Prompt for \(id)",
        choices: [QuizChoice(choiceId: "\(id)-a", text: "A"), QuizChoice(choiceId: "\(id)-b", text: "B")]
    )
}

private func recoverySession(
    attempt: Int? = 2,
    next: Int? = 2,
    status: QuizSessionStatus? = .ready
) -> QuizClientSession {
    QuizClientSession(
        sessionId: "sess-recovery",
        attemptNumber: attempt,
        nextAttemptNumber: next,
        status: status,
        questions: [recoveryQuestion("q-1")],
        passingScorePercent: 70,
        bookId: "b-test",
        chapterNumber: 1,
        tone: nil
    )
}

private func recoveryProgress(unlockedThrough: Int) -> BookProgress {
    BookProgress(
        currentChapterNumber: 1,
        unlockedThroughChapterNumber: unlockedThrough,
        completedChapters: [],
        bestScoreByChapter: [:],
        preferredVariant: nil,
        progressRev: 3
    )
}

@MainActor
private func recoveryModel(
    _ repository: FakeQuizRepository,
    session: QuizClientSession = recoverySession(),
    isOnline: Bool = true
) -> QuizModel {
    let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)
    model.injectActiveForPreview(
        session: session,
        selectedAnswers: ["q-1": "q-1-b"],
        isOnline: isOnline
    )
    return model
}

/// The button the sticky submit area would actually render for this model.
@MainActor
private func stickyAction(_ model: QuizModel) -> QuizView.PrimaryAction {
    QuizView.primaryAction(
        recorded: model.serverRecordedAttempt,
        unlockConfirmed: model.serverConfirmedUnlockedNextChapter,
        requiresServerRefresh: model.requiresServerRefresh,
        isOnline: model.isOnline
    )
}

/// The single banner the submit area would actually render for this model.
@MainActor
private func stickyBanner(_ model: QuizModel) -> QuizView.SubmitBanner {
    QuizView.submitBanner(
        requiresServerRefresh: model.requiresServerRefresh,
        isOnline: model.isOnline,
        allAnswered: model.allAnswered
    )
}

private let unverifiableFailure = AppError.server(
    code: "internal_error",
    message: "Something went wrong.",
    requestId: nil
)

// MARK: - Copy and control must agree

@Suite("Quiz recovery affordances")
struct QuizRecoveryAffordanceTests {

    @Test("the notice telling the user to refresh is backed by a refresh control")
    @MainActor
    func unverifiedNoticeOffersRefresh() async {
        let repository = FakeQuizRepository()
        await repository.setSubmitError(unverifiableFailure)
        let model = recoveryModel(repository)

        await model.submit()

        // The session itself is untouched and still submittable — which is
        // exactly why the old refresh trigger never fired here.
        #expect(model.submissionIsUnverified)
        #expect(model.requiresSessionRefresh == false)
        #expect(model.submissionMessage?.contains("Refresh") == true)
        #expect(model.requiresServerRefresh)
        #expect(stickyAction(model) == .refresh)
    }

    @Test("a server-recorded attempt on a submittable session still offers refresh")
    @MainActor
    func recordedAttemptOnReadySessionOffersRefresh() async {
        let refreshedSession = recoverySession(attempt: 3, next: 3, status: .ready)
        let refreshed = LoadedQuiz(
            response: QuizResponse(quiz: refreshedSession, progress: recoveryProgress(unlockedThrough: 1)),
            selectedAnswers: [:]
        )
        let repository = FakeQuizRepository(submissionOutcome: .refreshedAfterStale(refreshed))
        let model = recoveryModel(repository, session: recoverySession(attempt: 2, next: 2))

        await model.submit()

        #expect(model.serverRecordedAttempt == .recordedAwaitingRetry)
        #expect(model.requiresSessionRefresh == false)
        #expect(model.submissionMessage?.contains("Refresh") == true)
        #expect(stickyAction(model) == .refresh)
    }

    @Test("a confirmed pass with a confirmed unlock still offers Continue, not refresh")
    @MainActor
    func confirmedPassStillOffersContinue() async {
        let passedSession = recoverySession(attempt: 2, next: nil, status: .passed)
        let refreshed = LoadedQuiz(
            response: QuizResponse(quiz: passedSession, progress: recoveryProgress(unlockedThrough: 2)),
            selectedAnswers: [:]
        )
        let repository = FakeQuizRepository(submissionOutcome: .refreshedAfterStale(refreshed))
        let model = recoveryModel(repository)

        await model.submit()

        #expect(stickyAction(model) == .continueUnlocked)
    }

    @Test("a plain answerable session is unaffected and still submits")
    @MainActor
    func plainSessionStillSubmits() {
        let model = recoveryModel(FakeQuizRepository())
        #expect(model.requiresServerRefresh == false)
        #expect(stickyAction(model) == .submit)
        #expect(stickyBanner(model) == QuizView.SubmitBanner.none)
    }

    @Test("an offline session with nothing pending still saves a draft")
    @MainActor
    func offlineWithNothingPendingSavesDraft() {
        let model = recoveryModel(FakeQuizRepository(), isOnline: false)
        #expect(stickyAction(model) == .saveDraft)
        #expect(stickyBanner(model) == .offline)
    }
}

// MARK: - Never two contradictory instructions at once

@Suite("Quiz submit-area banner exclusivity")
struct QuizSubmitBannerExclusivityTests {

    @Test("the offline 'tap Submit Quiz' banner never sits under a refresh notice")
    @MainActor
    func offlineBannerYieldsToARefreshNotice() async {
        let repository = FakeQuizRepository()
        await repository.setSubmitError(.offline)
        let model = recoveryModel(repository, isOnline: false)

        await model.submit()

        #expect(model.submissionIsUnverified)
        // The offline copy tells the user to tap Submit Quiz; the notice above it
        // tells them to refresh first. Only one of the two may ever render.
        #expect(QuizView.savedDraftOfflineMessage.contains("Submit Quiz"))
        #expect(stickyBanner(model) == .refreshRequired)
        let shown = QuizView.refreshRequiredMessage(
            isOnline: model.isOnline,
            unverified: model.submissionIsUnverified,
            recorded: model.serverRecordedAttempt,
            sessionStatus: model.session?.status
        )
        #expect(!shown.contains("Submit Quiz"))
        #expect(shown.lowercased().contains("reconnect"))
    }

    @Test("refresh is not offered as an enabled control while offline")
    @MainActor
    func refreshIsDisabledOffline() {
        #expect(QuizView.primaryActionEnabled(.refresh, isOnline: false, canSubmit: true) == false)
        #expect(QuizView.primaryActionEnabled(.refresh, isOnline: true, canSubmit: false))
        #expect(QuizView.refreshAccessibilityLabel(isOnline: false)
            != QuizView.refreshAccessibilityLabel(isOnline: true))
        #expect(QuizView.refreshAccessibilityLabel(isOnline: false).lowercased().contains("offline"))
        #expect(QuizView.refreshBannerSymbol(isOnline: false) == "wifi.slash")
        #expect(QuizView.refreshBannerSymbol(isOnline: true) != QuizView.refreshBannerSymbol(isOnline: false))
    }

    @Test("a confirmed pass keeps its own copy even while offline")
    @MainActor
    func confirmedPassCopySurvivesOffline() {
        let message = QuizView.refreshRequiredMessage(
            isOnline: false,
            unverified: false,
            recorded: .passed,
            sessionStatus: .passed
        )
        #expect(message.contains("complete on the server"))
    }

    @Test("a cooling-down session keeps its server-stated reason")
    @MainActor
    func cooldownCopyIsPreserved() {
        let message = QuizView.refreshRequiredMessage(
            isOnline: true,
            unverified: false,
            recorded: .recordedAwaitingRetry,
            sessionStatus: .cooldown
        )
        #expect(message.contains("cooling down"))
    }
}

// MARK: - A refresh that reached no server confirms nothing

@Suite("Quiz cache-served refresh honesty")
struct QuizCachedRefreshHonestyTests {

    @Test("a cache-served refresh never erases an unconfirmed submission")
    @MainActor
    func cachedRefreshKeepsUnverifiedState() async {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(quiz: recoverySession(), progress: recoveryProgress(unlockedThrough: 1))
        )
        await repository.setSubmitError(unverifiableFailure)
        let model = recoveryModel(repository)
        await model.submit()
        #expect(model.submissionIsUnverified)

        await repository.setSubmitError(nil)
        await repository.setLoadIsServerConfirmed(false)
        await model.load()

        #expect(model.phase == .active)
        #expect(model.submissionIsUnverified, "cached bytes answer nothing about a sent attempt")
        #expect(model.submissionMessage == QuizModel.unverifiedSubmissionMessage)
        #expect(model.requiresServerRefresh)
    }

    @Test("a failed refresh keeps the pending marker for the next attempt")
    @MainActor
    func failedRefreshKeepsUnverifiedState() async {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(quiz: recoverySession(), progress: recoveryProgress(unlockedThrough: 1))
        )
        await repository.setSubmitError(unverifiableFailure)
        let model = recoveryModel(repository)
        await model.submit()
        #expect(model.submissionIsUnverified)

        await repository.setSubmitError(nil)
        await repository.setForcedError(.offline)
        await model.load()

        guard case .error = model.phase else {
            Issue.record("Expected .error phase, got \(model.phase)")
            return
        }
        #expect(model.submissionIsUnverified)
    }

    @Test("a genuine server refresh resolves a passed chapter instead of re-offering refresh")
    @MainActor
    func serverRefreshResolvesConfirmedPass() async {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(quiz: recoverySession(), progress: recoveryProgress(unlockedThrough: 1))
        )
        await repository.setSubmitError(unverifiableFailure)
        let model = recoveryModel(repository)
        await model.submit()
        #expect(model.submissionIsUnverified)

        // The server had in fact graded that attempt as a pass and unlocked the
        // next chapter. The refresh the user was told to take must settle it.
        await repository.setSubmitError(nil)
        await repository.setQuiz(
            QuizResponse(
                quiz: recoverySession(attempt: 2, next: nil, status: .passed),
                progress: recoveryProgress(unlockedThrough: 2)
            )
        )
        await model.load()

        #expect(model.submissionIsUnverified == false)
        #expect(model.serverRecordedAttempt == .passed)
        #expect(model.serverConfirmedUnlockedNextChapter)
        #expect(stickyAction(model) == .continueUnlocked, "a refresh that resolves nothing is a dead end")
    }

    @Test("a genuine server refresh does clear the pending marker")
    @MainActor
    func serverRefreshClearsUnverifiedState() async {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(quiz: recoverySession(), progress: recoveryProgress(unlockedThrough: 1))
        )
        await repository.setSubmitError(unverifiableFailure)
        let model = recoveryModel(repository)
        await model.submit()
        #expect(model.submissionIsUnverified)

        await repository.setSubmitError(nil)
        await model.load()

        #expect(model.submissionIsUnverified == false)
        #expect(model.submissionMessage == nil)
        #expect(model.requiresServerRefresh == false)
    }
}

// MARK: - One confirmed server truth renders one UI, whichever path reached it

@Suite("Quiz confirmed state on a plain load")
struct QuizConfirmedLoadStateTests {

    @Test("re-opening an already-passed chapter offers Continue, not a refresh")
    @MainActor
    func plainLoadOfPassedChapterOffersContinue() async {
        // Reader → Take Quiz on a chapter the account already passed: the server
        // answers `passed` with the unlock already granted.
        let repository = FakeQuizRepository(
            quiz: QuizResponse(
                quiz: recoverySession(attempt: 2, next: nil, status: .passed),
                progress: recoveryProgress(unlockedThrough: 2)
            )
        )
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)

        await model.load()

        #expect(model.phase == .active)
        #expect(model.serverRecordedAttempt == .passed)
        #expect(model.serverConfirmedUnlockedNextChapter)
        #expect(stickyAction(model) == .continueUnlocked)
        // Nothing was sent from this screen, so there is no attempt to report on.
        #expect(model.submissionMessage == nil)
    }

    @Test("a plain load and a stale-submit refresh agree on the same server truth")
    @MainActor
    func bothPathsAgreeOnConfirmedPass() async {
        let passed = QuizResponse(
            quiz: recoverySession(attempt: 2, next: nil, status: .passed),
            progress: recoveryProgress(unlockedThrough: 2)
        )

        let loadRepository = FakeQuizRepository(quiz: passed)
        let loaded = QuizModel(bookId: "b-test", chapterNumber: 1, repository: loadRepository)
        await loaded.load()

        let staleRepository = FakeQuizRepository(
            submissionOutcome: .refreshedAfterStale(LoadedQuiz(response: passed))
        )
        let refreshed = recoveryModel(staleRepository)
        await refreshed.submit()

        #expect(loaded.serverRecordedAttempt == refreshed.serverRecordedAttempt)
        #expect(loaded.serverConfirmedUnlockedNextChapter == refreshed.serverConfirmedUnlockedNextChapter)
        #expect(stickyAction(loaded) == stickyAction(refreshed))
    }

    @Test("a cooling-down chapter is recorded but never claims an unlock")
    @MainActor
    func plainLoadOfCooldownClaimsNoUnlock() async {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(
                quiz: recoverySession(attempt: 3, next: 3, status: .cooldown),
                progress: recoveryProgress(unlockedThrough: 1)
            )
        )
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)

        await model.load()

        #expect(model.serverRecordedAttempt == .recordedAwaitingRetry)
        #expect(model.serverConfirmedUnlockedNextChapter == false)
        #expect(stickyAction(model) == .refresh)
        #expect(model.result == nil)
    }

    @Test("a cache-served passed session confirms no unlock")
    @MainActor
    func cachedLoadOfPassedChapterConfirmsNothing() async {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(
                quiz: recoverySession(attempt: 2, next: nil, status: .passed),
                progress: recoveryProgress(unlockedThrough: 2)
            )
        )
        await repository.setLoadIsServerConfirmed(false)
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)

        await model.load()

        // Cached bytes are not the server answering now, so nothing here may be
        // presented as a confirmed unlock.
        #expect(model.serverRecordedAttempt == nil)
        #expect(model.serverConfirmedUnlockedNextChapter == false)
        #expect(stickyAction(model) == .refresh)
    }

    @Test("a plain ready session stays submittable and claims nothing")
    @MainActor
    func plainLoadOfReadySessionClaimsNothing() async {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(quiz: recoverySession(), progress: recoveryProgress(unlockedThrough: 1))
        )
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)

        await model.load()

        #expect(model.serverRecordedAttempt == nil)
        #expect(model.serverConfirmedUnlockedNextChapter == false)
        #expect(model.requiresServerRefresh == false)
        #expect(stickyAction(model) == .submit)
    }
}
