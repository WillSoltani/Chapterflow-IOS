import Models
import CoreKit

#if DEBUG
/// In-memory ``QuizRepository`` for unit tests and SwiftUI previews.
///
/// Seed it with stubs, then inspect ``recordedResponses`` and ``savedDraft``.
/// An optional `forcedError` makes every call throw.
public actor FakeQuizRepository: QuizRepository {

    public var quizStub: QuizResponse?
    public var submitStub: QuizAttemptResult?
    public var forcedError: AppError?
    public var submitError: AppError?
    public var draftError: QuizDraftError?
    public var restoredAnswers: [String: String] = [:]
    public var submissionOutcome: QuizSubmissionOutcome?

    public private(set) var recordedResponses: [QuizAnswerSubmission] = []
    public private(set) var recordedAttemptNumber: Int?
    public private(set) var savedDraft: [String: String] = [:]
    public private(set) var draftSaveCount: Int = 0
    public private(set) var networkSubmitCount: Int = 0

    /// When `true`, submit confirms the local draft and performs no transport.
    public var simulateOfflineSubmit: Bool = false
    /// When `false`, `loadQuiz` reports a cache-served load that reached no server.
    public var loadIsServerConfirmed: Bool = true
    /// The `quiz.result` block `loadQuiz` reports, as a live load would decode it.
    public var recordedAttemptStub: RecordedQuizAttempt?
    /// The probe ``QuizModel`` adopts on load. Answers `true` until a test says
    /// otherwise, mirroring a device with a usable path.
    public private(set) var connectivity: @Sendable () -> Bool = { true }

    public init(
        quiz: QuizResponse? = nil,
        submitResult: QuizAttemptResult? = nil,
        error: AppError? = nil,
        offlineSubmit: Bool = false,
        restoredAnswers: [String: String] = [:],
        submissionOutcome: QuizSubmissionOutcome? = nil
    ) {
        self.quizStub = quiz
        self.submitStub = submitResult
        self.forcedError = error
        self.simulateOfflineSubmit = offlineSubmit
        self.restoredAnswers = restoredAnswers
        self.submissionOutcome = submissionOutcome
    }

    /// Sets the probe a loading ``QuizModel`` adopts, making the quiz screen's
    /// connectivity deterministic without any environment or path monitor.
    public func setConnectivityProbe(_ probe: @escaping @Sendable () -> Bool) {
        connectivity = probe
    }

    public func connectivityProbe() -> @Sendable () -> Bool {
        connectivity
    }

    public func setDraftError(_ error: QuizDraftError?) {
        draftError = error
    }

    /// Fails only the network submit, leaving quiz loading and draft saves intact.
    public func setSubmitError(_ error: AppError?) {
        submitError = error
    }

    /// Replaces what a subsequent load returns, so a test can move the server on.
    public func setQuiz(_ quiz: QuizResponse?) {
        quizStub = quiz
    }

    /// Replaces the stored answers a subsequent load brings back.
    public func setRestoredAnswers(_ answers: [String: String]) {
        restoredAnswers = answers
    }

    /// Makes `loadQuiz` answer from "cache" — a load that confirms nothing.
    public func setLoadIsServerConfirmed(_ confirmed: Bool) {
        loadIsServerConfirmed = confirmed
    }

    /// Makes `loadQuiz` carry this server `quiz.result` block.
    public func setRecordedAttempt(_ attempt: RecordedQuizAttempt?) {
        recordedAttemptStub = attempt
    }

    /// Fails every call, including quiz loading.
    public func setForcedError(_ error: AppError?) {
        forcedError = error
    }

    public func getQuiz(bookId: String, n: Int, tone: ToneKey?) async throws -> QuizResponse {
        if let e = forcedError { throw e }
        guard let stub = quizStub else { throw AppError.notFound }
        return stub
    }

    public func loadQuiz(bookId: String, n: Int, tone: ToneKey?) async throws -> LoadedQuiz {
        LoadedQuiz(
            response: try await getQuiz(bookId: bookId, n: n, tone: tone),
            selectedAnswers: restoredAnswers,
            isServerConfirmed: loadIsServerConfirmed,
            recordedAttempt: recordedAttemptStub
        )
    }

    public func saveDraft(
        bookId: String,
        n: Int,
        session: QuizClientSession,
        selectedAnswers: [String: String]
    ) async throws {
        if let draftError { throw draftError }
        if let forcedError { throw forcedError }
        savedDraft = selectedAnswers
        draftSaveCount += 1
    }

    public func submitAttempt(
        bookId: String,
        n: Int,
        session: QuizClientSession,
        responses: [QuizAnswerSubmission]
    ) async throws -> QuizSubmissionOutcome {
        let draft = Dictionary(
            uniqueKeysWithValues: responses.map {
                ($0.questionId, $0.selectedChoiceId)
            }
        )
        try await saveDraft(
            bookId: bookId,
            n: n,
            session: session,
            selectedAnswers: draft
        )
        recordedResponses = responses
        recordedAttemptNumber = session.attemptNumber
        if simulateOfflineSubmit {
            return .draftSavedRequiresConnection
        }
        networkSubmitCount += 1
        if let submitError { throw submitError }
        if let e = forcedError { throw e }
        if let submissionOutcome { return submissionOutcome }
        guard let stub = submitStub else { throw AppError.notFound }
        return .graded(stub, draftCleared: true)
    }
}
#endif
