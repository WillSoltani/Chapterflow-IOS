import Foundation

// MARK: - Submission

/// A single selected answer to be sent to the server.
public struct QuizAnswerSubmission: Codable, Sendable, Equatable {
    public let questionId: String
    public let selectedChoiceId: String

    public init(questionId: String, selectedChoiceId: String) {
        self.questionId = questionId
        self.selectedChoiceId = selectedChoiceId
    }
}

/// The request body for `POST .../submit`.
///
/// `timezone` is the device's IANA zone. The deployed route reads it
/// (`submit/route.ts:37-72`) and stamps the streak's `lastActiveDate` in that
/// zone, falling back to UTC when it is absent (`quiz-submit-service.ts:619-622`)
/// — so without it the server's "today" and the app's disagreed for every
/// reader not on UTC (CL-046, OD-29).
struct QuizSubmitRequest: Encodable, Sendable {
    let attemptNumber: Int
    let responses: [QuizAnswerSubmission]
    let timezone: String
}

// MARK: - Events

/// Body of `POST /book/me/quiz/{bookId}/{n}/events`.
///
/// It can be built only for the two event types the deployed route accepts
/// (`me/quiz/[bookId]/[chapterNumber]/events/route.ts:30-49`):
/// `quiz_explanation_opened` with a non-blank `questionId`, and
/// `next_chapter_clicked`. Anything else is a 400 `invalid_event`, so it is not
/// expressible here. It encodes exactly `{"eventType"}` plus `"questionId"`
/// when present.
///
/// Nothing in the app sends it today: the route is an account-keyed analytics
/// sink, and analytics are opt-in (OD-15). It and ``Endpoints/postQuizEvent(bookId:n:event:)``
/// stay only because the contract inventory requires an iOS producer for every
/// registered operation (`quiz-event.post`).
public struct QuizEventPayload: Encodable, Sendable, Equatable {
    public let eventType: String
    public let questionId: String?

    private init(eventType: String, questionId: String?) {
        self.eventType = eventType
        self.questionId = questionId
    }

    /// The reader opened a question's explanation. `nil` when `questionId` is
    /// blank, which the route rejects.
    public static func explanationOpened(questionId: String) -> QuizEventPayload? {
        let trimmed = questionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return QuizEventPayload(eventType: "quiz_explanation_opened", questionId: trimmed)
    }

    /// The reader moved on to the next chapter from the quiz.
    public static let nextChapterClicked = QuizEventPayload(eventType: "next_chapter_clicked", questionId: nil)

    private enum CodingKeys: String, CodingKey { case eventType, questionId }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventType, forKey: .eventType)
        try container.encodeIfPresent(questionId, forKey: .questionId)
    }
}
