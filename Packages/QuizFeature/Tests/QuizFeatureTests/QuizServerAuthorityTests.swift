import Testing
import Foundation
import SwiftData
import Networking
@testable import QuizFeature
import Models
import CoreKit
import Persistence

// MARK: - Fixtures

private func authorityQuestion(_ id: String) -> QuizQuestion {
    QuizQuestion(
        questionId: id,
        prompt: "Prompt for \(id)",
        choices: [QuizChoice(choiceId: "\(id)-a", text: "A"), QuizChoice(choiceId: "\(id)-b", text: "B")]
    )
}

private func authoritySession(
    attempt: Int? = 2,
    next: Int? = 2,
    status: QuizSessionStatus? = .ready
) -> QuizClientSession {
    QuizClientSession(
        sessionId: "sess-authority",
        attemptNumber: attempt,
        nextAttemptNumber: next,
        status: status,
        questions: [authorityQuestion("q-1")],
        passingScorePercent: 70,
        bookId: "b-test",
        chapterNumber: 1,
        tone: nil
    )
}

private func authorityProgress(unlockedThrough: Int) -> BookProgress {
    BookProgress(
        currentChapterNumber: 1,
        unlockedThroughChapterNumber: unlockedThrough,
        completedChapters: unlockedThrough > 1 ? [1] : [],
        bestScoreByChapter: [:],
        preferredVariant: nil,
        progressRev: 3
    )
}

@MainActor
private func activeModel(
    _ repository: FakeQuizRepository,
    session: QuizClientSession = authoritySession()
) -> QuizModel {
    let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)
    model.injectActiveForPreview(session: session, selectedAnswers: ["q-1": "q-1-b"])
    return model
}

// MARK: - Server authority over pass, result and unlock

@Suite("Quiz server authority")
struct QuizServerAuthorityTests {

    @Test("a server-recorded pass is never rendered as 'submit this again'")
    @MainActor
    func serverRecordedPassIsNotRenderedAsResubmit() async {
        let passedSession = authoritySession(attempt: 2, next: nil, status: .passed)
        let refreshed = LoadedQuiz(
            response: QuizResponse(quiz: passedSession, progress: authorityProgress(unlockedThrough: 2)),
            selectedAnswers: [:]
        )
        let repository = FakeQuizRepository(submissionOutcome: .refreshedAfterStale(refreshed))
        let model = activeModel(repository)

        await model.submit()

        // The server says this chapter's quiz is already passed. Telling the user
        // to review and submit again contradicts confirmed server state.
        #expect(model.submissionMessage?.contains("submitting again") != true)
        #expect(model.serverRecordedAttempt == .passed)
        #expect(model.serverConfirmedUnlockedNextChapter)
    }

    @Test("a server cooldown after a recorded attempt is not reported as a quiz change")
    @MainActor
    func serverRecordedCooldownIsNotRenderedAsResubmit() async {
        let cooldownSession = authoritySession(attempt: 3, next: 3, status: .cooldown)
        let refreshed = LoadedQuiz(
            response: QuizResponse(quiz: cooldownSession, progress: authorityProgress(unlockedThrough: 1)),
            selectedAnswers: [:]
        )
        let repository = FakeQuizRepository(submissionOutcome: .refreshedAfterStale(refreshed))
        let model = activeModel(repository)

        await model.submit()

        #expect(model.submissionMessage?.contains("submitting again") != true)
        #expect(model.serverRecordedAttempt == .recordedAwaitingRetry)
        #expect(model.serverConfirmedUnlockedNextChapter == false)
        #expect(model.result == nil)
    }

    @Test("a genuinely changed ready session still asks the user to review it")
    @MainActor
    func changedReadySessionStillAsksForReview() async {
        let refreshedSession = authoritySession(attempt: 2, next: 2, status: .ready)
        let refreshed = LoadedQuiz(
            response: QuizResponse(quiz: refreshedSession, progress: authorityProgress(unlockedThrough: 1)),
            selectedAnswers: [:]
        )
        let repository = FakeQuizRepository(submissionOutcome: .refreshedAfterStale(refreshed))
        let model = activeModel(repository, session: authoritySession(attempt: 2, next: 2))

        await model.submit()

        #expect(model.submissionMessage?.contains("submitting again") == true)
        #expect(model.serverRecordedAttempt == nil)
        #expect(model.phase == .active)
    }

    @Test("an unconfirmed submission reads as unverified, never as a plain saved draft")
    @MainActor
    func unconfirmedSubmissionReadsAsUnverified() async {
        let repository = FakeQuizRepository()
        await repository.setSubmitError(
            .server(code: "internal_error", message: "Something went wrong.", requestId: nil)
        )
        let model = activeModel(repository)

        await model.submit()

        // The POST may already have been graded server-side. The app must not
        // imply the attempt never left the device.
        #expect(model.submissionIsUnverified)
        #expect(model.result == nil)
        #expect(model.unlockedNextChapter == false)
        #expect(model.phase == .active)
    }

    @Test("a definitively rejected submission is not laundered into an unverified state")
    @MainActor
    func rejectedSubmissionIsNotUnverified() async {
        let repository = FakeQuizRepository()
        await repository.setSubmitError(.forbidden)
        let model = activeModel(repository)

        await model.submit()

        #expect(model.submissionIsUnverified == false)
        #expect(model.phase == .active)
        #expect(model.result == nil)
    }

    @Test("a later confirmed load clears an unverified submission marker")
    @MainActor
    func reloadClearsUnverifiedMarker() async {
        let repository = FakeQuizRepository(
            quiz: QuizResponse(quiz: authoritySession(), progress: authorityProgress(unlockedThrough: 1))
        )
        await repository.setSubmitError(.offline)
        let model = activeModel(repository)
        await model.submit()
        #expect(model.submissionIsUnverified)

        await repository.setSubmitError(nil)
        await model.load()

        #expect(model.submissionIsUnverified == false)
        #expect(model.serverRecordedAttempt == nil)
    }
}

// MARK: - Designed states: pending vs. answered

@Suite("Quiz submission notice states")
struct QuizSubmissionNoticeStateTests {

    @Test("an unconfirmed submission never speaks like a graded answer")
    @MainActor
    func unverifiedNoticeIsDistinct() {
        let symbol = QuizView.noticeSymbol(unverified: true, recorded: nil)
        let spoken = QuizView.noticeAccessibilityPrefix(unverified: true, recorded: nil)
        #expect(symbol == "arrow.triangle.2.circlepath")
        #expect(spoken.contains("Not confirmed"))
        #expect(symbol != QuizView.noticeSymbol(unverified: false, recorded: .passed))
        #expect(spoken != QuizView.noticeAccessibilityPrefix(unverified: false, recorded: .passed))
    }

    @Test("every notice state is visually and audibly distinguishable")
    @MainActor
    func noticeStatesAreDistinguishable() {
        let states: [(Bool, QuizModel.ServerRecordedAttempt?)] = [
            (true, nil), (false, .passed), (false, .recordedAwaitingRetry), (false, nil),
        ]
        let symbols = states.map { QuizView.noticeSymbol(unverified: $0.0, recorded: $0.1) }
        #expect(Set(symbols).count == states.count)
        let spoken = states.map { QuizView.noticeAccessibilityPrefix(unverified: $0.0, recorded: $0.1) }
        #expect(Set(spoken).count == 3, "recorded states share one spoken prefix; pending and plain differ")
    }

    @Test("an unverified submission never reads as a locally decided pass or fail")
    @MainActor
    func unverifiedCopyClaimsNoVerdict() {
        let copy = QuizModel.unverifiedSubmissionMessage.lowercased()
        #expect(copy.contains("couldn't confirm"))
        #expect(!copy.contains("passed"))
        #expect(!copy.contains("failed"))
        #expect(!copy.contains("wrong"))
    }
}

// MARK: - Nothing is sent for a session that has ended

@Suite("Quiz submit session scope", .serialized)
struct QuizSubmitSessionScopeTests {

    @Test("no refresh request is issued for an account whose session ended mid-submit")
    @MainActor
    func staleRefreshIsNotIssuedAfterSessionEnds() async throws {
        let container = try PersistenceController(storage: .inMemory).container
        let permit = SessionWorkPermit()
        let session = authoritySession(attempt: 2, next: 2)
        let client = SessionEndingQuizClient(permit: permit)
        let repository = LiveQuizRepository(
            client: client,
            container: container,
            reachability: ReachabilityService(),
            accountID: "account-a",
            workPermit: permit,
            connectivityCheck: { true }
        )

        await #expect(throws: (any Error).self) {
            _ = try await repository.submitAttempt(
                bookId: "b-test",
                n: 1,
                session: session,
                responses: [QuizAnswerSubmission(questionId: "q-1", selectedChoiceId: "q-1-b")]
            )
        }

        // The submit POST is the only request A's ended session may have produced.
        let paths = await client.recordedPaths
        #expect(paths == ["/book/me/quiz/b-test/1/submit"])
    }
}

/// Ends the account session at the moment the submit POST is answered with a
/// stale-attempt error, so any follow-up request would belong to a session that
/// no longer exists.
private actor SessionEndingQuizClient: APIClientProtocol {
    private(set) var recordedPaths: [String] = []
    private let permit: SessionWorkPermit

    init(permit: SessionWorkPermit) {
        self.permit = permit
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        recordedPaths.append(endpoint.path)
        if endpoint.path.hasSuffix("/submit") {
            permit.invalidate()
            throw AppError.server(code: "quiz_session_stale", message: "Refresh required", requestId: nil)
        }
        throw AppError.notFound
    }
}
