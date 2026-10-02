import Foundation

/// A completed Q&A exchange in the "Ask the book" thread.
///
/// Only an answer the server finished (`done`) becomes an `AskMessage`; a
/// partial answer never does. Persisted through ``StoredAskMessage``.
public struct AskMessage: Sendable, Identifiable {
    public let id: UUID
    /// The question the user typed.
    public let question: String
    /// Optional excerpt the user had selected when the sheet was opened. It was
    /// not sent: the deployed Ask route never reads `context`.
    public let selectionContext: String?
    /// The server-generated answer (may contain Markdown inline syntax).
    public let answer: String
    /// Chapter numbers the answer text itself cites ("Chapter 3", "[Ch. 3]"),
    /// within the book's chapter count when known (``AskCitations``).
    public let citations: [Int]
    /// Legacy stored flag from the deferred on-device path (OD-09). Nothing sets
    /// it any more; it is kept so threads stored by earlier builds still decode.
    public let isOnDeviceAnswer: Bool

    public init(
        id: UUID = UUID(),
        question: String,
        selectionContext: String?,
        answer: String,
        citations: [Int],
        isOnDeviceAnswer: Bool = false
    ) {
        self.id = id
        self.question = question
        self.selectionContext = selectionContext
        self.answer = answer
        self.citations = citations
        self.isOnDeviceAnswer = isOnDeviceAnswer
    }
}
