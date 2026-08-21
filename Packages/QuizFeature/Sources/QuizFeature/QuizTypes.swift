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
struct QuizSubmitRequest: Encodable, Sendable {
    let attemptNumber: Int
    let responses: [QuizAnswerSubmission]
}

// MARK: - Events

/// Payload for a quiz lifecycle event (analytics / server-side tracking).
public struct QuizEventPayload: Encodable, Sendable {
    public let eventType: String
    public let questionId: String?

    public init(eventType: String, questionId: String? = nil) {
        self.eventType = eventType
        self.questionId = questionId
    }
}

/// Loosely-typed acknowledgement from the events endpoint.
/// The server may return `{}` or a minimal JSON object; we accept anything.
struct QuizEventAck: Decodable, Sendable {
    // Intentionally empty — any decodable JSON object is accepted.
    init(from decoder: Decoder) throws {}
}
