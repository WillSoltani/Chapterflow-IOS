import Foundation
import Models
import CoreKit

// The single place that decides what the server has actually confirmed about a
// chapter's quiz. Every path into ``QuizModel`` — a stale-submit refresh and an
// ordinary load alike — reads its answer from here, so one confirmed server
// truth can never render two different screens. Nothing in this file infers,
// grades or unlocks anything locally: it only reports fields the server sent.
extension QuizModel {

    /// Server-confirmed disposition of this chapter's quiz.
    ///
    /// Only ever set from a response that genuinely reached the server — never
    /// inferred locally, and never accompanied by a locally computed score.
    public enum ServerRecordedAttempt: Equatable, Sendable {
        /// The server reports this chapter's quiz as passed.
        case passed
        /// The server consumed the attempt and has not (yet) opened a usable one.
        case recordedAwaitingRetry

        var message: String {
            switch self {
            case .passed:
                String(localized: "The server has already recorded a passing attempt for this chapter.")
            case .recordedAwaitingRetry:
                String(localized: "The server already recorded that attempt. Refresh to see where this chapter stands.")
            }
        }
    }

    static let unverifiedSubmissionMessage = String(
        localized: "We couldn't confirm whether your answers reached the server. Refresh this quiz before submitting again."
    )

    /// What the server has told us so far about an attempt this device sent.
    struct PendingServerConfirmation {
        let recorded: ServerRecordedAttempt?
        let unverified: Bool
        let attemptLimitReached: Bool
        let attemptLimitRefusedAt: Date?
        let freeBookRefusal: UserFacingError?
        let unlockedNextChapter: Bool
        let message: String?

        /// Whether a try the server may have graded still waits for an answer. A
        /// refused try was never graded, so a refusal alone does not count.
        var concernsSentAttempt: Bool { recorded != nil || unverified }
    }

    /// True while a refusal in force means that another submit can only be refused.
    public var submitRefused: Bool {
        attemptLimitReached || freeBookRefusal != nil
    }

    /// `error` as the free-book check's refusal, or `nil` for anything else.
    static func freeBookRefusal(_ error: any Error) -> UserFacingError? {
        UserFacingError.mapping(error).flatMap { $0.isFreeBookRefusal ? $0 : nil }
    }

    /// The longest a refused try can stay refused: the server counts tries inside
    /// a sliding hour (`_lib/quiz-submit-service.ts:409-424`).
    static let attemptLimitWindow: TimeInterval = 60 * 60

    /// The notice for the server's hourly limit on tries (429
    /// `attempt_rate_limited`). The repository stores the draft before it sends a
    /// try, so a refused one never loses the answers.
    static let attemptLimitMessage = String(
        localized: "You've tried this quiz several times in the last hour. Please try again in about an hour. Your answers are saved."
    )

    /// The same notice when the answers on screen are not in the stored draft.
    static let attemptLimitMessageWithoutDraft = String(
        localized: "You've tried this quiz several times in the last hour. Please try again in about an hour."
    )

    /// What one server-confirmed response says about this chapter's quiz.
    struct ServerConfirmation {
        let recorded: ServerRecordedAttempt?
        /// `true` only when the server's own progress places the unlock boundary
        /// past this chapter. Never a local guess, never derived from a score.
        let unlockedNextChapter: Bool
    }

    /// Reads the server's disposition of `chapterNumber` out of a response that
    /// genuinely reached the server.
    ///
    /// `submittedAttempt` is supplied only when this device just sent one, which
    /// is what lets a re-opened `ready` session count as proof the server
    /// consumed it. A plain load passes `nil` and so claims nothing from `ready`.
    static func serverConfirmation(
        in loaded: LoadedQuiz,
        chapterNumber: Int,
        submittedAttempt: Int?
    ) -> ServerConfirmation {
        let recorded = recordedAttempt(
            in: loaded.response.quiz,
            submittedAttempt: submittedAttempt
        )
        return ServerConfirmation(
            recorded: recorded,
            unlockedNextChapter: recorded != nil
                && loaded.response.progress.unlockedThroughChapterNumber > chapterNumber
        )
    }

    /// The score the server recorded for this chapter's latest attempt, when a
    /// load may show it: the load reached the server on this call, its session
    /// is `cooldown` or `passed`, and the body carried a non-null `quiz.result`
    /// (`_lib/quiz-session.ts:489-499`). Anything else exposes nothing, and no
    /// branch derives a score from the questions.
    static func serverRecordedScore(in loaded: LoadedQuiz) -> RecordedQuizAttempt? {
        guard loaded.isServerConfirmed else { return nil }
        switch loaded.response.quiz.status {
        case .cooldown, .passed:
            return loaded.recordedAttempt
        case .ready, .unknown, nil:
            return nil
        }
    }

    /// Reads server-confirmed proof that this chapter already has an outcome.
    ///
    /// `nil` means the response proves nothing of the kind — the session simply
    /// differs from, or matches, the one on screen.
    static func recordedAttempt(
        in refreshed: QuizClientSession,
        submittedAttempt: Int?
    ) -> ServerRecordedAttempt? {
        switch refreshed.status {
        case .passed:
            return .passed
        case .cooldown:
            return .recordedAwaitingRetry
        case .ready:
            guard let submittedAttempt,
                  let refreshedAttempt = refreshed.attemptNumber,
                  refreshedAttempt > submittedAttempt else {
                return nil
            }
            return .recordedAwaitingRetry
        case .unknown, nil:
            return nil
        }
    }

    /// Whether a failed submit leaves the server outcome genuinely unknown.
    ///
    /// The client sees a mapped ``AppError``, not a status code, so any transport
    /// or server-class failure may have been applied before the response was
    /// lost. Only errors that prove the request was refused before it could be
    /// graded — auth, permission, validation, missing route, throttling, and a
    /// `.server` value carrying a `refusal` (a 400, 402 or typed 403 the server
    /// answered before grading) — are treated as definitively not applied.
    static func leavesSubmissionUnverified(_ error: AppError) -> Bool {
        switch error {
        case .offline, .server(_, _, _, nil), .decoding, .verifierUnavailable:
            return true
        case .unauthenticated, .reauthRequired, .forbidden, .invalidInput, .notFound, .rateLimited, .server:
            return false
        }
    }
}
