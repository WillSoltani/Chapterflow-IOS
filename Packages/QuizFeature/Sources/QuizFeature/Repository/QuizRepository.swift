import Foundation
import Models
import CoreKit

/// A quiz response plus any locally restored answers for the exact same attempt.
public struct LoadedQuiz: Sendable {
    public let response: QuizResponse
    public let selectedAnswers: [String: String]
    /// `true` only when this load actually reached the server on this call.
    ///
    /// A cache-served load answers nothing about an attempt this device already
    /// sent, so callers must not treat it as server confirmation.
    public let isServerConfirmed: Bool
    /// The body's `quiz.result` block, when the server sent a non-null one.
    /// A cache-served load never carries it (the cache stores the session only).
    public let recordedAttempt: RecordedQuizAttempt?

    public init(
        response: QuizResponse,
        selectedAnswers: [String: String] = [:],
        isServerConfirmed: Bool = true,
        recordedAttempt: RecordedQuizAttempt? = nil
    ) {
        self.response = response
        self.selectedAnswers = selectedAnswers
        self.isServerConfirmed = isServerConfirmed
        self.recordedAttempt = recordedAttempt
    }
}

/// The attempt the server says it recorded: the quiz GET's `quiz.result`
/// block (`QuizSessionAttemptSummary`, `_lib/quiz-session.ts:38-45`, emitted at
/// `:489-499`). Every field is required: a block missing one decodes as no
/// recorded attempt, never as a score worked out on the device.
public struct RecordedQuizAttempt: Decodable, Sendable, Equatable {
    public let scorePercent: Int
    public let correctAnswers: Int
    public let totalQuestions: Int
    public let passed: Bool

    public init(scorePercent: Int, correctAnswers: Int, totalQuestions: Int, passed: Bool) {
        self.scorePercent = scorePercent
        self.correctAnswers = correctAnswers
        self.totalQuestions = totalQuestions
        self.passed = passed
    }
}

/// Result of one explicit submit action. No case represents automatic replay.
public enum QuizSubmissionOutcome: Sendable {
    case graded(QuizAttemptResult, draftCleared: Bool)
    case draftSavedRequiresConnection
    case refreshedAfterStale(LoadedQuiz)
}

public enum QuizDraftError: Error, LocalizedError, Sendable, Equatable {
    case storageUnavailable
    case missingAttemptNumber
    case invalidResponses

    public var errorDescription: String? {
        switch self {
        case .storageUnavailable:
            "We couldn't save this quiz draft. Please keep this screen open and try again."
        case .missingAttemptNumber:
            "Refresh this quiz before submitting."
        case .invalidResponses:
            "Answer every question before submitting."
        }
    }
}

/// Data contract for the Quiz feature.
///
/// All grading is server-authoritative: `submit` sends the user's choices and
/// returns the scored ``QuizAttemptResult``. **Never evaluate correctness
/// client-side; never ship answer keys in the bundle.**
public protocol QuizRepository: Sendable {
    /// This repository's own reachability probe (NET-02): a point-in-time read
    /// of the ONE shared `ReachabilityService`, and the SAME
    /// `@Sendable () -> Bool` the repository consults before it puts a submit on
    /// the wire.
    ///
    /// ``QuizModel`` adopts it in `load()`, so the quiz screen's offline banner
    /// and its primary action report what the transport measured instead of an
    /// assumption. It is a protocol REQUIREMENT with no default extension on
    /// purpose: a defaulted `{ true }` would reintroduce exactly the unmeasured
    /// "online" this exists to remove, and would do it silently.
    func connectivityProbe() async -> @Sendable () -> Bool

    /// Fetches a fresh quiz client session for the given chapter.
    func getQuiz(bookId: String, n: Int, tone: ToneKey?) async throws -> QuizResponse

    /// Loads the quiz and restores answers only for the same attempt/question assignment.
    func loadQuiz(bookId: String, n: Int, tone: ToneKey?) async throws -> LoadedQuiz

    /// Persists a partial or complete account-scoped draft without submitting it.
    func saveDraft(
        bookId: String,
        n: Int,
        session: QuizClientSession,
        selectedAnswers: [String: String]
    ) async throws

    /// Performs at most one canonical online POST for an explicit user action.
    func submitAttempt(
        bookId: String,
        n: Int,
        session: QuizClientSession,
        responses: [QuizAnswerSubmission]
    ) async throws -> QuizSubmissionOutcome
}

public extension QuizRepository {
    func loadQuiz(bookId: String, n: Int, tone: ToneKey?) async throws -> LoadedQuiz {
        LoadedQuiz(response: try await getQuiz(bookId: bookId, n: n, tone: tone))
    }
}
