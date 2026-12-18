import CoreKit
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
    /// The zone the increment was measured in (H6); omitted when `nil`.
    let timezone: String?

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
        self.timezone = increment.timezone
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
    /// The zone the increment was measured in (H6); omitted when `nil`.
    let timezone: String?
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
        sessionId: String?, listeningSeconds: Double?, occurredAt: Date? = nil, timezone: String? = nil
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
        self.timezone = timezone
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

/// `POST /book/books/{bookId}/ask`: exactly the keys the deployed route reads
/// (`ask/route.ts:46` `question`, `:60` `history`, `:113` `chapterNumber`).
///
/// There is no passage and no tone: the route reads neither, so a selected
/// passage reaches the server only inside `question`. Optional keys are omitted
/// when `nil`; `chapterNumber` is a JSON integer when present.
struct AskBookBody: Encodable, Sendable {
    let question: String
    let history: [AskConversationTurn]?
    let chapterNumber: Int?
}

// MARK: - Commitments
//
// No `static func` lives in this file: the contract inventory treats every
// `static func` in an `Endpoint*.swift` file as an endpoint producer
// (`scripts/contracts/generate_ios_native_inventory.py` `discover_producers`).
// The rules below are initializers and instance members for that reason.

/// The commitment create form's ONE composition rule, and the route's bounds.
///
/// The form asks for a trigger ("If this happens…") and an action ("Then I
/// will…"). They reach the wire's single `ifThenPlan` as
/// `"If <trigger>, then <action>"`, after trimming each part, dropping one
/// leading "if"/"then" the reader typed (the form already supplies them) and
/// trailing `,`/`.`/`;`/`:` on the trigger. Nothing is truncated: a plan
/// outside 10–500 characters is refused (``CommitmentTextCheck``).
public struct CommitmentPlan: Sendable, Equatable {
    /// `me/commitments/route.ts:34`: `ifThenPlan.trim().length` in 10…500.
    public static let bounds = 10...500

    public let text: String

    public init(trigger: String, action: String) {
        var cause = dropLeadingWord("if", from: trimmed(trigger))
        while let last = cause.last, ",.;:".contains(last) { cause.removeLast() }
        let effect = dropLeadingWord("then", from: trimmed(action))
        text = "If \(trimmed(cause)), then \(effect)"
    }

    public init(text: String) { self.text = text }

    public var check: CommitmentTextCheck { CommitmentTextCheck(text, bounds: Self.bounds) }
}

/// A follow-up reflection: `[commitmentId]/route.ts:43-48`, trimmed 10…1000.
public struct CommitmentReflection: Sendable, Equatable {
    public static let bounds = 10...1000

    public let text: String

    public init(_ text: String) { self.text = text }

    public var check: CommitmentTextCheck { CommitmentTextCheck(text, bounds: Self.bounds) }
}

/// A length check measured exactly as the server measures: trimmed UTF-16
/// code units (JavaScript's `.trim().length`).
public enum CommitmentTextCheck: Equatable, Sendable {
    case ok
    case tooShort(length: Int, minimum: Int)
    case tooLong(length: Int, maximum: Int)

    public init(_ text: String, bounds: ClosedRange<Int>) {
        let length = trimmed(text).utf16.count
        if length < bounds.lowerBound {
            self = .tooShort(length: length, minimum: bounds.lowerBound)
        } else if length > bounds.upperBound {
            self = .tooLong(length: length, maximum: bounds.upperBound)
        } else {
            self = .ok
        }
    }
}

/// The chapter number inside a `"<bookId>-chNN"` chapter id (the manifest's
/// scheme), for the legacy create labels only.
public struct CommitmentChapterReference: Sendable, Equatable {
    public let number: Int?

    public init(chapterId: String) {
        guard let range = chapterId.range(of: "-ch", options: .backwards),
              let value = Int(chapterId[range.upperBound...]), value >= 1 else {
            number = nil
            return
        }
        number = value
    }
}

/// The follow-up the reader chose (`[commitmentId]/route.ts:31,37,137`).
public enum CommitmentFollowUpAction: String, Sendable, Equatable {
    case complete
    case skip
}

/// `POST /book/me/commitments`: exactly `{bookId, chapterNumber, ifThenPlan,
/// followUpDays}` (`me/commitments/route.ts:27-36`). Refuses, before sending,
/// what the route would reject.
///
/// `chapterNumber` is required and ≥ 1 for every in-app create. Only the legacy
/// SyncEngine labels (`requireChapter: false`) may carry an unreadable chapter
/// id; that body omits `chapterNumber` (never `0`) and the server refuses it
/// with 400 `invalid_chapter`. Nothing in production enqueues that drain.
struct CreateCommitmentBody: Encodable, Sendable {
    let bookId: String
    let chapterNumber: Int?
    let ifThenPlan: String
    let followUpDays: Int

    init(
        validatingBookId bookId: String, chapterNumber: Int?, ifThenPlan: String?, followUpDays: Int,
        requireChapter: Bool = true
    ) throws {
        let book = trimmed(bookId)
        guard !book.isEmpty else { throw AppError.invalidInput("A commitment needs its book.") }
        if let chapterNumber, chapterNumber < 1 {
            throw AppError.invalidInput("A commitment needs its chapter.")
        }
        if requireChapter, chapterNumber == nil {
            throw AppError.invalidInput("A commitment needs its chapter.")
        }
        let plan = CommitmentPlan(text: ifThenPlan ?? "")
        guard plan.check == .ok else {
            throw AppError.invalidInput("A plan must be 10 to 500 characters.")
        }
        guard [3, 7].contains(followUpDays) else {
            throw AppError.invalidInput("The follow-up is 3 or 7 days.")
        }
        self.bookId = book
        self.chapterNumber = chapterNumber
        self.ifThenPlan = trimmed(plan.text)
        self.followUpDays = followUpDays
    }
}

/// `PATCH /book/me/commitments/{id}`: `{"action":"complete",
/// "followThroughReflection":…,"outcome"?}` or exactly `{"action":"skip"}`.
struct UpdateCommitmentBody: Encodable, Sendable {
    let action: String
    let followThroughReflection: String?
    let outcome: String?

    init(validating action: CommitmentFollowUpAction, reflection: String?, outcome: String?) throws {
        switch action {
        case .skip:
            followThroughReflection = nil
            self.outcome = nil
        case .complete:
            let note = CommitmentReflection(reflection ?? "")
            guard note.check == .ok else {
                throw AppError.invalidInput("A reflection must be 10 to 1000 characters.")
            }
            if let outcome, !["helped", "partly", "didnt"].contains(outcome) {
                throw AppError.invalidInput("Unknown outcome.")
            }
            followThroughReflection = trimmed(note.text)
            self.outcome = outcome
        }
        self.action = action.rawValue
    }
}

private func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func dropLeadingWord(_ word: String, from text: String) -> String {
    guard text.lowercased().hasPrefix(word + " ") else { return text }
    return trimmed(String(text.dropFirst(word.count + 1)))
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
