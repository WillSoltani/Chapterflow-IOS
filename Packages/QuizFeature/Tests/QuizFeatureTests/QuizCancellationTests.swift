import Foundation
import SwiftData
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import QuizFeature

/// A cancelled quiz request is cancellation, never a failure (V3-05, the
/// CR2-networking-auth-core-11 remainder, red-team Z1).
///
/// `URLSession` reports a cancelled task as `URLError(.cancelled)`, not
/// `CancellationError`. Before this fix the quiz caught only the latter, so a
/// cancelled load, submit or draft save fell through to
/// `error.localizedDescription` and showed transport text ("cancelled") as an
/// error. Every site now uses CoreKit's `Error.isCancellation`.
@Suite("Quiz cancellation is session-scoped", .serialized)
@MainActor
struct QuizCancellationTests {

    /// The three shapes a cancelled request arrives in.
    enum Shape: String, CaseIterable, Sendable {
        case cancellationError, urlErrorCancelled, bridgedNSError

        var error: any Error {
            switch self {
            case .cancellationError: CancellationError()
            case .urlErrorCancelled: URLError(.cancelled)
            case .bridgedNSError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            }
        }
    }

    private static let question = QuizQuestion(
        questionId: "q-1",
        prompt: "Which?",
        choices: [QuizChoice(choiceId: "q-1-a", text: "A"), QuizChoice(choiceId: "q-1-b", text: "B")]
    )

    private static let session = QuizClientSession(
        sessionId: "sess-cancel",
        attemptNumber: 1,
        nextAttemptNumber: 1,
        status: .ready,
        questions: [question],
        passingScorePercent: 70,
        bookId: "b-cancel",
        chapterNumber: 1,
        tone: nil
    )

    private static let response = QuizResponse(
        quiz: session,
        progress: BookProgress(
            currentChapterNumber: 1,
            unlockedThroughChapterNumber: 1,
            completedChapters: [],
            bestScoreByChapter: [:],
            preferredVariant: nil,
            progressRev: 1
        )
    )

    /// Error text is any message a cancellation could have leaked into.
    private func shownErrorText(_ model: QuizModel) -> [String] {
        var text: [String] = []
        if case .error(let message) = model.phase { text.append(message) }
        if case .failed(let message) = model.draftState { text.append(message) }
        if let message = model.submissionMessage { text.append(message) }
        return text
    }

    @Test("cancelling the owning task mid-fetch keeps the previous question and shows no error", arguments: Shape.allCases)
    func cancelledReloadKeepsThePreviousQuestion(_ shape: Shape) async throws {
        let repository = CancellableQuizRepository(response: Self.response, cancellation: shape.error)
        let model = QuizModel(bookId: "b-cancel", chapterNumber: 1, repository: repository)
        await model.load()
        #expect(model.phase == .active)
        #expect(model.session == Self.session)

        await repository.suspendNextLoad()
        let reload = Task { await model.load() }
        #expect(await repository.waitUntilSuspended(), "the reload must reach the transport")
        reload.cancel()
        await reload.value

        #expect(shownErrorText(model).isEmpty, "a cancellation renders no text: \(shownErrorText(model))")
        #expect(model.phase == .idle, "the cancelled load returns to rest, as a CancellationError always did")
        #expect(model.session == Self.session, "the previous question state stays in place")
    }

    @Test("cancelling a submit mid-request leaves the quiz active with no message", arguments: Shape.allCases)
    func cancelledSubmitShowsNoMessage(_ shape: Shape) async throws {
        let repository = CancellableQuizRepository(response: Self.response, cancellation: shape.error)
        let model = QuizModel(bookId: "b-cancel", chapterNumber: 1, repository: repository)
        model.injectActiveForPreview(session: Self.session, selectedAnswers: ["q-1": "q-1-b"])

        await repository.suspendNextSubmit()
        let submit = Task { await model.submit() }
        #expect(await repository.waitUntilSuspended(), "the submit must reach the transport")
        submit.cancel()
        await submit.value

        #expect(shownErrorText(model).isEmpty, "a cancellation renders no text: \(shownErrorText(model))")
        #expect(model.phase == .active)
        #expect(model.submissionIsUnverified == false)
        #expect(model.session == Self.session)
    }

    @Test("a draft save that ends in cancellation is not reported as a failed save", arguments: Shape.allCases)
    func cancelledDraftSaveIsNotAFailure(_ shape: Shape) async throws {
        let repository = CancellableQuizRepository(response: Self.response, cancellation: shape.error)
        await repository.failNextDraftSaveWithCancellation()
        let model = QuizModel(bookId: "b-cancel", chapterNumber: 1, repository: repository)
        model.injectActiveForPreview(session: Self.session)

        model.selectAnswer("q-1-a", for: "q-1")
        #expect(await repository.waitForDraftSaveAttempt(), "the draft save must run")
        try await Task.sleep(for: .milliseconds(50))

        #expect(shownErrorText(model).isEmpty, "a cancellation renders no text: \(shownErrorText(model))")
        #expect(model.selectedAnswers == ["q-1": "q-1-a"], "the user's answer stays selected")
    }

    @Test("the live repository rethrows a cancelled fetch instead of answering from its cache")
    func liveRepositoryDoesNotLaunderCancellationIntoCache() async throws {
        let container = try PersistenceController(storage: .inMemory).container
        let cachedRow = try CachedQuizState.from(
            Self.session,
            userId: "account-a",
            bookId: "b-cancel",
            chapterNumber: 1
        )
        container.mainContext.insert(cachedRow)
        try container.mainContext.save()

        for shape in [Shape.urlErrorCancelled, .bridgedNSError, .cancellationError] {
            let repository = LiveQuizRepository(
                client: CancelledTransportClient(error: shape.error),
                container: container,
                reachability: ReachabilityService(),
                accountID: "account-a",
                connectivityCheck: { true }
            )
            await #expect(throws: CancellationError.self, "\(shape.rawValue) is cancellation, not a reason to serve the cache") {
                _ = try await repository.loadQuiz(bookId: "b-cancel", n: 1, tone: nil)
            }
        }
    }
}

// MARK: - Doubles

/// A transport whose every request ends the way a cancelled `URLSession` task does.
private actor CancelledTransportClient: APIClientProtocol {
    private let error: any Error

    init(error: any Error) { self.error = error }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw error
    }
}

/// A quiz repository whose next load or submit suspends until its task is
/// cancelled, then fails with the transport's cancellation shape. Bounded: a
/// suspension that is never cancelled fails after 30 s instead of hanging.
private actor CancellableQuizRepository: QuizRepository {
    private let response: QuizResponse
    private let cancellation: any Error
    private var suspendLoad = false
    private var suspendSubmit = false
    private var draftCancels = false
    private var suspended = false
    private var draftAttempts = 0

    init(response: QuizResponse, cancellation: any Error) {
        self.response = response
        self.cancellation = cancellation
    }

    func suspendNextLoad() { suspendLoad = true }
    func suspendNextSubmit() { suspendSubmit = true }
    func failNextDraftSaveWithCancellation() { draftCancels = true }

    func waitUntilSuspended() async -> Bool {
        for _ in 0..<2_000 where !suspended {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return suspended
    }

    func waitForDraftSaveAttempt() async -> Bool {
        for _ in 0..<2_000 where draftAttempts == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return draftAttempts > 0
    }

    private func suspendUntilCancelled() async -> any Error {
        suspended = true
        try? await Task.sleep(for: .seconds(30))
        return Task.isCancelled ? cancellation : AppError.server(code: "never_cancelled", message: "never cancelled", requestId: nil)
    }

    nonisolated func connectivityProbe() async -> @Sendable () -> Bool { { true } }

    func getQuiz(bookId: String, n: Int, tone: ToneKey?) async throws -> QuizResponse {
        try await loadQuiz(bookId: bookId, n: n, tone: tone).response
    }

    func loadQuiz(bookId: String, n: Int, tone: ToneKey?) async throws -> LoadedQuiz {
        if suspendLoad {
            suspendLoad = false
            throw await suspendUntilCancelled()
        }
        return LoadedQuiz(response: response, selectedAnswers: [:])
    }

    func saveDraft(bookId: String, n: Int, session: QuizClientSession, selectedAnswers: [String: String]) async throws {
        draftAttempts += 1
        if draftCancels {
            draftCancels = false
            throw cancellation
        }
    }

    func submitAttempt(
        bookId: String,
        n: Int,
        session: QuizClientSession,
        responses: [QuizAnswerSubmission]
    ) async throws -> QuizSubmissionOutcome {
        if suspendSubmit {
            suspendSubmit = false
            throw await suspendUntilCancelled()
        }
        return .draftSavedRequiresConnection
    }
}
