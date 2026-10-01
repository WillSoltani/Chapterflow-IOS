import Foundation

// Request bodies for factories in `Endpoint.swift`.
//
// Extracted from those factories (which must STAY in `Endpoint.swift` — the
// sealed contract inventory pins every producer to its source path, and the
// required "Native Contract Semantics" job fails when a producer moves) so that
// file stays inside the 600-line budget. These are data shapes, not producers:
// nothing here constructs a request.

/// The body for a POST whose whole meaning is its path (`{}` on the wire).
struct EmptyRequestBody: Encodable, Sendable {}

// MARK: - Library

/// `POST /book/me/saved`.
struct SavedToggleBody: Encodable, Sendable {
    let bookId: String
    let saved: Bool
}

/// `PATCH /book/me/books/{bookId}/state` — preferred reading variant only.
struct PreferredVariantBody: Encodable, Sendable {
    let preferredVariant: String
}

/// `POST /book/me/reviews/{cardId}` — FSRS grade 1…4.
struct ReviewGradeBody: Encodable, Sendable {
    let rating: Int
}

/// `POST /book/me/gifts`.
struct CreateGiftBody: Encodable, Sendable {
    let giftType: String
}

// MARK: - Reading sessions

/// The reading body the deployed route reads.
///
/// `deltaMs` and `occurredAt` are the only keys with a server-side effect
/// (`app/app/api/book/me/reading-sessions/route.ts:44-60`). `event`, `bookId`,
/// `chapterId`, and `sessionId` are client correlation context; `bookId` is also
/// read by the route, the rest are ignored.
struct ReadingSessionEventBody: Encodable, Sendable {
    let event: String
    let bookId: String
    let chapterId: String
    let sessionId: String?
    let deltaMs: Int
    let occurredAt: Date?

    /// - Throws: ``ReadingSessionContractError/deltaOutOfRange(_:)`` when the
    ///   increment falls outside the deployed 1…3_600_000 range, so a request
    ///   the validator is guaranteed to reject with 400 is never built.
    init(
        event: String, bookId: String, chapterId: String,
        sessionId: String?, increment: ReadingSessionIncrement
    ) throws {
        self.event = event
        self.bookId = bookId
        self.chapterId = chapterId
        self.sessionId = sessionId
        self.deltaMs = try ReadingSessionContract.validate(deltaMs: increment.deltaMs)
        // Selects the server-side reading DAY (route.ts:56-60).
        self.occurredAt = increment.occurredAt
    }
}

/// The listening body. Same route, same crediting mechanism as reading: the
/// `deltaMs` increment. `listeningSeconds` and `source` are correlation context
/// — no deployed handler reads a `source` key.
struct AudioSessionEventBody: Encodable, Sendable {
    let event: String
    let bookId: String
    let chapterNumber: Int
    let sessionId: String?
    let listeningSeconds: Double?
    let deltaMs: Int
    let occurredAt: Date?
    let source: String

    /// - Parameter listeningSeconds: INCREMENTAL wall-clock listening since the
    ///   last posted event. It converts directly into `deltaMs`.
    /// - Parameter occurredAt: when the measured interval ENDED. `nil` lets the
    ///   route default to server now (`route.ts:56-60`), which is right for a
    ///   live post; a durable row replayed from the SYNC-03 outbox carries the
    ///   original instant so a commute banked offline is still credited to the
    ///   reading DAY it happened on, not to whenever the drain ran.
    /// - Throws: ``ReadingSessionContractError/deltaOutOfRange(_:)`` when the
    ///   increment is absent, non-finite, or rounds below one millisecond — a
    ///   lifecycle-only event is refused rather than padded with invented time.
    init(
        event: String, bookId: String, chapterNumber: Int,
        sessionId: String?, listeningSeconds: Double?, occurredAt: Date? = nil
    ) throws {
        self.event = event
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.sessionId = sessionId
        self.listeningSeconds = listeningSeconds
        self.deltaMs = try ReadingSessionContract.deltaMs(
            fromIncrementalSeconds: listeningSeconds
        )
        self.occurredAt = occurredAt
        self.source = "audio"
    }
}

// MARK: - Reader

/// Cursor-only `PATCH /book/me/books/{bookId}/state`. Never carries a locked or
/// completed set: gating is server truth.
struct CursorPatchBody: Encodable, Sendable {
    let lastReadChapterId: String
    let currentChapterId: String
}

// MARK: - Ask the book

/// `POST /book/books/{bookId}/ask`.
struct AskBookBody: Encodable, Sendable {
    let question: String
    let context: String?
    let tone: String?
    let history: [AskConversationTurn]?
}

// MARK: - Commitments

/// `POST /book/me/commitments`.
struct CreateCommitmentBody: Encodable, Sendable {
    let bookId: String
    let chapterId: String
    let ifStatement: String
    let thenStatement: String
    let followUpDays: Int
}

/// `PATCH /book/me/commitments/{id}` — reflection + outcome.
struct UpdateCommitmentBody: Encodable, Sendable {
    let reflection: String
    let outcome: String
}

// MARK: - Flow points

/// `POST /book/me/flow-points/redeem` — exactly `{"rewardId":…}`
/// (`me/flow-points/redeem/route.ts:51-54`). There is no `action`.
struct RedeemFlowPointsBody: Encodable, Sendable {
    let rewardId: String
}

/// `POST /book/me/shop` (cosmetic purchase) — exactly `{"itemId":…}`
/// (`me/shop/route.ts:107`).
struct ShopPurchaseBody: Encodable, Sendable {
    let itemId: String
}

// MARK: - Account lifecycle

/// `POST /book/me/account/delete` — the deployed route's server-side
/// confirmation guard.
///
/// The route compares `confirm` against the literal `"DELETE"` and answers
/// `400 confirmation_required` for anything else, so this value is part of the
/// contract, not a client-side nicety.
struct AccountDeleteConfirmationBody: Encodable, Sendable {
    let confirm = "DELETE"
}
