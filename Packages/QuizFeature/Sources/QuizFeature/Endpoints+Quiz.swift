import Foundation
import Networking

extension Endpoints {
    /// `POST /book/me/quiz/{bookId}/{n}/submit`
    ///
    /// Submit all selected answers and receive the server-graded ``QuizAttemptResult``.
    /// **Never grade answers client-side — this endpoint is the sole source of truth.**
    public static func submitQuiz(
        bookId: String,
        n: Int,
        attemptNumber: Int,
        responses: [QuizAnswerSubmission],
        timeZone: TimeZone = .current
    ) throws -> Endpoint {
        let encodedBook = bookId.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed
        ) ?? bookId
        return try Endpoint(
            method: .post,
            path: "/book/me/quiz/\(encodedBook)/\(n)/submit",
            body: QuizSubmitRequest(
                attemptNumber: attemptNumber,
                responses: responses,
                timezone: timeZone.identifier
            )
        )
    }

    // There is deliberately NO inline answer-check producer here.
    //
    // The deployed backend does serve one — POST /book/me/quiz/{bookId}/{n}/check,
    // body { responses: [{questionId, selectedChoiceId}], attemptNumber?, tone? },
    // success { results: [{questionId, isCorrect}] } — but nothing in this app
    // asks a question of it: the quiz reveals correctness only after /submit,
    // from QuizAttemptResult.questionResults. WP-CONTRACT-04 removed the
    // `checkQuizAnswer` factory that used to sit here rather than re-point it,
    // because it had zero production callers (AGENTS §3) AND aimed at
    // /book/books/{bookId}/chapters/{n}/quiz/check, a route the backend has
    // never exposed. Its response type also decoded `correctChoiceId`, the
    // answer key the real route deliberately withholds (SEC-QUIZ-LEAK / H3), so
    // resurrecting it verbatim would encode a leak the backend closed.
    //
    // If inline per-question feedback is ever built, write the producer THEN,
    // against the contract above, with the consumer that needs it.

    /// `POST /book/me/quiz/{bookId}/{n}/events`
    ///
    /// Kept for the contract inventory only (`quiz-event.post` needs an iOS
    /// producer); nothing in the app calls it. The route is an account-keyed
    /// analytics sink, and analytics are opt-in (OD-15). ``QuizEventPayload``
    /// can carry only the two event types the route accepts. Remove both once
    /// the backend registry drops `quiz-event.post`.
    public static func postQuizEvent(
        bookId: String,
        n: Int,
        event: QuizEventPayload
    ) throws -> Endpoint {
        try Endpoint(
            method: .post,
            path: "/book/me/quiz/\(bookId)/\(n)/events",
            body: event
        )
    }
}
