import Foundation

// MARK: - ProgressCursorPayload

/// Payload for ``MutationKind/progressCursor``.
///
/// Carries enough context to replay `PATCH /book/me/books/{bookId}/state`
/// with the cursor fields only — the SyncEngine never writes gating fields.
public struct ProgressCursorPayload: Codable, Sendable {
    public let bookId: String
    public let chapterId: String

    public init(bookId: String, chapterId: String) {
        self.bookId = bookId
        self.chapterId = chapterId
    }
}

// MARK: - QuizSubmitPayload

/// Payload for ``MutationKind/quizSubmit``.
///
/// The `sessionId` is the server-issued ID from `QuizClientSession.sessionId`.
/// It identifies a quiz attempt, but the current backend contract does not
/// establish that a repeated value is an idempotency proof. Local duplicates
/// must remain durable until server application is authoritative.
///
/// **No answer keys are stored here.** Grading is always server-side.
public struct QuizSubmitPayload: Codable, Sendable {
    public let bookId: String
    public let chapterNumber: Int
    public let sessionId: String
    /// Maps `questionId` → `selectedChoiceId`. Never contains correct answers.
    public let answers: [String: String]

    public init(bookId: String, chapterNumber: Int, sessionId: String, answers: [String: String]) {
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.sessionId = sessionId
        self.answers = answers
    }
}

// MARK: - ReviewGradePayload

/// Payload for ``MutationKind/reviewGrade``.
public struct ReviewGradePayload: Codable, Sendable {
    public let cardId: String
    /// FSRS rating: 1=Again, 2=Hard, 3=Good, 4=Easy.
    public let rating: Int

    public init(cardId: String, rating: Int) {
        self.cardId = cardId
        self.rating = rating
    }
}

// MARK: - CommitmentPayload

/// Payload for ``MutationKind/commitment``.
///
/// Either creates a new commitment (`commitmentId == nil`) or submits the
/// follow-up reflection/outcome for an existing one (`commitmentId != nil`).
public struct CommitmentPayload: Codable, Sendable {
    /// Non-nil → update path (reflection + outcome); nil → create path.
    public let commitmentId: String?
    public let bookId: String
    public let chapterId: String
    public let ifStatement: String?
    public let thenStatement: String?
    public let followUpDays: Int?
    /// Follow-up reflection text (update path only).
    public let reflection: String?
    /// Outcome raw value (update path only): `"helped"`, `"partly"`, or `"didnt"`.
    public let outcome: String?

    public init(
        commitmentId: String? = nil,
        bookId: String,
        chapterId: String,
        ifStatement: String? = nil,
        thenStatement: String? = nil,
        followUpDays: Int? = nil,
        reflection: String? = nil,
        outcome: String? = nil
    ) {
        self.commitmentId = commitmentId
        self.bookId = bookId
        self.chapterId = chapterId
        self.ifStatement = ifStatement
        self.thenStatement = thenStatement
        self.followUpDays = followUpDays
        self.reflection = reflection
        self.outcome = outcome
    }
}

// MARK: - SavedTogglePayload

/// Payload for ``MutationKind/savedToggle``.
public struct SavedTogglePayload: Codable, Sendable {
    public let bookId: String
    public let saved: Bool

    public init(bookId: String, saved: Bool) {
        self.bookId = bookId
        self.saved = saved
    }
}

// MARK: - ReadingSessionPayload

/// Payload for ``MutationKind/readingSession``.
///
/// The deployed `POST /book/me/reading-sessions` records an additive `deltaMs`
/// increment and issues no session identity
/// (`app/app/api/book/me/reading-sessions/route.ts:52,135`), so a replayable
/// reading-session row must carry the measured increment and the moment it
/// ended — the latter selects the server-side reading DAY, keeping a post
/// drained the next morning on the day it was actually read.
public struct ReadingSessionPayload: Codable, Sendable {
    /// `"start"`, `"heartbeat"`, or `"end"`. Client correlation context; the
    /// deployed route does not branch on it.
    public let event: String
    public let bookId: String
    public let chapterId: String
    /// Client-minted session identity. Never server-issued.
    public let sessionId: String?
    /// Measured active reading, in milliseconds. `nil` in rows written before
    /// the deltaMs contract landed: such a row cannot be replayed without
    /// inventing a duration, so dispatch holds it instead of guessing.
    public let deltaMs: Int?
    /// When the measured interval ended.
    public let occurredAt: Date?

    public init(
        event: String,
        bookId: String,
        chapterId: String,
        sessionId: String?,
        deltaMs: Int?,
        occurredAt: Date? = nil
    ) {
        self.event = event
        self.bookId = bookId
        self.chapterId = chapterId
        self.sessionId = sessionId
        self.deltaMs = deltaMs
        self.occurredAt = occurredAt
    }
}
