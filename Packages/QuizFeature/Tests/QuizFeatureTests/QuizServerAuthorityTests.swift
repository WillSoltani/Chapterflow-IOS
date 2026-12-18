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

// MARK: - DISMISS: a recorded attempt surfaces on reopen

/// The deployed quiz GET body for a chapter cooling down after a failed attempt,
/// copied from the shape `buildQuizClientSession` returns
/// (`app/app/api/book/_lib/quiz-session.ts:438-509`; `result` at `:489-499` is
/// non-null because `status !== "ready"` and the stored attempt matches the
/// question count) inside the route's `{quiz, progress}` envelope
/// (`books/[bookId]/chapters/[chapterNumber]/quiz/route.ts:126-150`).
private let deployedCooldownQuizBody = """
{"quiz":{"chapterId":"ch-ah-1","chapterNumber":1,"title":"Chapter 1","passingScorePercent":80,"status":"cooldown",
  "attemptNumber":1,"nextAttemptNumber":2,"attemptsCount":1,"failureStreak":1,"cooldownSeconds":42,
  "nextAttemptAvailableAt":"2026-01-01T00:01:00.000Z","highestScorePercent":50,"unlockedNextChapter":false,
  "latestAttemptAt":"2026-01-01T00:00:00.000Z",
  "questions":[{"questionId":"q1","prompt":"First?","choices":[{"choiceId":"c1a","text":"A"},{"choiceId":"c1b","text":"B"}],
    "selectedChoiceId":"c1b","correctChoiceId":"c1a","isCorrect":false},
   {"questionId":"q2","prompt":"Second?","choices":[{"choiceId":"c2a","text":"A"},{"choiceId":"c2b","text":"B"}],
    "selectedChoiceId":"c2a","correctChoiceId":"c2a","isCorrect":true}],
  "result":{"attemptNumber":1,"scorePercent":50,"correctAnswers":1,"totalQuestions":2,"passed":false,
    "submittedAt":"2026-01-01T00:00:00.000Z"},
  "history":[{"attemptNumber":1,"scorePercent":50,"correctAnswers":1,"totalQuestions":2,"passed":false,
    "submittedAt":"2026-01-01T00:00:00.000Z"}]},
 "progress":{"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
"""

/// Answers the quiz GET with a fixed deployed body, decoded through the app's
/// canonical decoder, and records every path it was asked for.
private actor FixedQuizBodyClient: APIClientProtocol {
    private(set) var recordedPaths: [String] = []
    private var body: String

    init(body: String) { self.body = body }

    func setBody(_ body: String) { self.body = body }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        recordedPaths.append(endpoint.path)
        guard endpoint.path.hasSuffix("/quiz") else { throw AppError.notFound }
        return try JSONCoding.decoder.decode(T.self, from: Data(body.utf8))
    }
}

private final class ConnectivitySwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var connected = true
    var isConnected: Bool { lock.withLock { connected } }
    func set(_ value: Bool) { lock.withLock { connected = value } }
}

@Suite("Quiz recorded attempt on reopen", .serialized)
struct QuizRecordedAttemptTests {

    @MainActor
    private func liveModel(
        client: FixedQuizBodyClient,
        connectivity: ConnectivitySwitch
    ) throws -> QuizModel {
        let repository = LiveQuizRepository(
            client: client,
            container: try PersistenceController(storage: .inMemory).container,
            reachability: ReachabilityService(),
            accountID: "account-a",
            connectivityCheck: { connectivity.isConnected }
        )
        return QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)
    }

    @Test("a recorded failed attempt shows its server score on reopen")
    @MainActor
    func aRecordedFailedAttemptShowsItsServerScoreOnReopen() async throws {
        let client = FixedQuizBodyClient(body: deployedCooldownQuizBody)
        let model = try liveModel(client: client, connectivity: ConnectivitySwitch())

        await model.load()

        #expect(await client.recordedPaths == ["/book/books/b-test/chapters/1/quiz"])
        #expect(model.session?.status == .cooldown)
        let recorded = try #require(model.serverRecordedScore, "the server's quiz.result block must surface")
        #expect(recorded == RecordedQuizAttempt(scorePercent: 50, correctAnswers: 1, totalQuestions: 2, passed: false))
        // Rendered labelled as the server's record, with the server's figures.
        let spoken = String(localized: QuizRecordedAttemptCard.spokenSummary(recorded))
        #expect(spoken.contains("Recorded by the server"))
        #expect(spoken.contains("50 percent"))
        #expect(spoken.contains("1 of 2 correct"))
        #expect(spoken.contains("not passed"))
        // The server-authority behaviour around it is unchanged.
        #expect(model.serverRecordedAttempt == .recordedAwaitingRetry)
        #expect(model.result == nil, "a reopen is not a fresh grade")
    }

    @Test("a cache-served load never shows a recorded score")
    @MainActor
    func aCacheServedLoadNeverShowsARecordedScore() async throws {
        let connectivity = ConnectivitySwitch()
        let client = FixedQuizBodyClient(body: deployedCooldownQuizBody)
        let model = try liveModel(client: client, connectivity: connectivity)
        await model.load()  // caches the cooldown session for this account

        // Offline: the same chapter reopens from the account cache, which
        // reached no server on this call. (Whether the online load showed the
        // score is `aRecordedFailedAttemptShowsItsServerScoreOnReopen`'s claim;
        // this test holds on both sides of that decode.)
        connectivity.set(false)
        await model.load()
        #expect(model.phase == .active)
        #expect(model.serverRecordedScore == nil)

        // A stubbed load that claims a result but reached no server shows none.
        let fake = FakeQuizRepository(
            quiz: QuizResponse(quiz: authoritySession(attempt: 1, next: 2, status: .cooldown),
                               progress: authorityProgress(unlockedThrough: 1))
        )
        await fake.setRecordedAttempt(RecordedQuizAttempt(scorePercent: 50, correctAnswers: 1, totalQuestions: 2, passed: false))
        await fake.setLoadIsServerConfirmed(false)
        let cached = QuizModel(bookId: "b-test", chapterNumber: 1, repository: fake)
        await cached.load()
        #expect(cached.serverRecordedScore == nil)
    }

    @Test("a ready session or a body without result shows no score, and nothing is derived")
    @MainActor
    func readyOrResultlessLoadsShowNoScore() async throws {
        let withoutResult = deployedCooldownQuizBody.replacingOccurrences(
            of: #""result":{"attemptNumber":1,"scorePercent":50,"correctAnswers":1,"totalQuestions":2,"passed":false,"#
                + "\n" + #"    "submittedAt":"2026-01-01T00:00:00.000Z"},"#,
            with: #""result":null,"#
        )
        #expect(withoutResult != deployedCooldownQuizBody, "the fixture edit must apply")
        let client = FixedQuizBodyClient(body: withoutResult)
        let model = try liveModel(client: client, connectivity: ConnectivitySwitch())
        await model.load()
        #expect(model.session?.status == .cooldown)
        #expect(model.serverRecordedScore == nil, "graded questions are never turned into a score")

        let ready = deployedCooldownQuizBody.replacingOccurrences(of: #""status":"cooldown""#, with: #""status":"ready""#)
        await client.setBody(ready)
        await model.load()
        #expect(model.session?.status == .ready)
        #expect(model.serverRecordedScore == nil)
    }

    @Test("a recorded pass surfaces as passed")
    @MainActor
    func aRecordedPassSurfaces() async throws {
        let passed = deployedCooldownQuizBody
            .replacingOccurrences(of: #""status":"cooldown""#, with: #""status":"passed""#)
            .replacingOccurrences(of: #""scorePercent":50,"correctAnswers":1,"totalQuestions":2,"passed":false,"#
                + "\n" + #"    "submittedAt""#,
                with: #""scorePercent":100,"correctAnswers":2,"totalQuestions":2,"passed":true,"submittedAt""#)
        let model = try liveModel(client: FixedQuizBodyClient(body: passed), connectivity: ConnectivitySwitch())
        await model.load()
        #expect(model.serverRecordedScore == RecordedQuizAttempt(scorePercent: 100, correctAnswers: 2, totalQuestions: 2, passed: true))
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
