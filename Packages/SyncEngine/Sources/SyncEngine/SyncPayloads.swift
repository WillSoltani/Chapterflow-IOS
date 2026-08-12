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

// MARK: - ListeningSessionPayload

/// Payload for ``MutationKind/listeningSession``.
///
/// The audio half of `POST /book/me/reading-sessions`. Same route and same
/// crediting mechanism as ``ReadingSessionPayload`` — an additive `deltaMs`
/// (`app/app/api/book/_lib/book-metrics-repo.ts:111`) — but the audio wire body
/// is keyed by chapter NUMBER and carries `source: "audio"`, so a listening row
/// cannot be replayed through the reading shape without mislabelling it.
///
/// `occurredAt` is the moment the measured interval ENDED, and it is the reason
/// this row can wait: it selects the server-side reading DAY
/// (`…/reading-sessions/route.ts:56-60`), so listening banked while nothing
/// could transmit it — a link that died mid-chapter, a post the server refused,
/// an app killed seconds after a chapter finished — is still credited to the day
/// it happened when the drain runs the next morning.
///
/// It does NOT yet carry a commute listened to with the radio off: a chapter's
/// audio still cannot start without a connection, which is recorded as an open
/// routed drift (contract-drift-ledger.json, audio-plan.get [offline_playback])
/// and belongs to the download owner, not here.
public struct ListeningSessionPayload: Codable, Sendable {
    /// `"heartbeat"`, `"end"`, or `"handoff"`. Client correlation context; the
    /// deployed route does not branch on it.
    public let event: String
    public let bookId: String
    /// 1-based chapter number — the audio route's chapter key.
    public let chapterNumber: Int
    /// Client-minted, per-player identity. Never server-issued: the deployed
    /// route returns no session id (`route.ts:135`).
    public let sessionId: String?
    /// Measured active listening, in milliseconds. Optional so a row written by
    /// a future producer that omits it is HELD rather than replayed with an
    /// invented duration.
    public let deltaMs: Int?
    /// When the measured interval ended.
    public let occurredAt: Date?

    public init(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        deltaMs: Int?,
        occurredAt: Date? = nil
    ) {
        self.event = event
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.sessionId = sessionId
        self.deltaMs = deltaMs
        self.occurredAt = occurredAt
    }
}

// MARK: - SafetyBlockPayload

/// Payload for ``MutationKind/safetyBlock``.
///
/// One kind carries both directions so block and unblock of the same person
/// share a causal stream and can never be applied out of order — an unblock that
/// overtook its block would leave the server holding a block the user has
/// already lifted.
///
/// Mirrored verbatim by `SocialFeature.SafetyBlockJournalPayload`, which writes
/// these rows without importing this module; `SafetyJournalPayloadPinTests`
/// pins the two shapes together.
public struct SafetyBlockPayload: Codable, Sendable, Equatable {
    /// The user being blocked or unblocked.
    public let userId: String
    /// `true` places the block, `false` lifts it.
    public let blocked: Bool

    public init(userId: String, blocked: Bool) {
        self.userId = userId
        self.blocked = blocked
    }
}

// MARK: - SafetyReportPayload

/// Payload for ``MutationKind/safetyReport``.
///
/// `reportKey` is client-minted and is the ONLY identity the reporting screen
/// can ask about afterwards: the server's `reportId` does not exist until the
/// report is accepted, and the row's `mutationId` is gone by the time an answer
/// is available. It is therefore also the acknowledgement subject.
public struct SafetyReportPayload: Codable, Sendable, Equatable {
    /// Client-minted, stable across every retry and relaunch of this report.
    public let reportKey: String
    public let targetUserId: String?
    public let contentId: String?
    public let contentType: String?
    /// The wire reason code (`ReportReason.rawValue` on the client side).
    public let reason: String
    public let details: String?

    public init(
        reportKey: String,
        targetUserId: String?,
        contentId: String?,
        contentType: String?,
        reason: String,
        details: String?
    ) {
        self.reportKey = reportKey
        self.targetUserId = targetUserId
        self.contentId = contentId
        self.contentType = contentType
        self.reason = reason
        self.details = details
    }
}
