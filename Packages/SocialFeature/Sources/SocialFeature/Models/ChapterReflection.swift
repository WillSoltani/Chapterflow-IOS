import Foundation
import Models

// MARK: - Server model

/// A reflection the user wrote for one example of a chapter, as the server
/// stores it.
///
/// Decodes the items of `GET /book/me/reflections/{bookId}/{n}` and the
/// `reflection` of a `POST` answer in the W1-BE-NOTEBOOK shape (backend base
/// e2326db, `_lib/reflection-core.ts` `reflectionItemToChapterReflection`):
/// `reflectionId, bookId, chapterN, exampleId, text, createdAt, updatedAt,
/// feedbackText`. Unknown keys are ignored.
public struct ChapterReflection: Codable, Sendable, Identifiable, Equatable {
    public let reflectionId: String
    public let bookId: String
    public let chapterN: Int
    /// The chapter example this reflection answers. The server keeps one
    /// reflection per example (latest text wins). `nil` only when the server
    /// sent none, which no W1 item does.
    public let exampleId: String?
    public let text: String
    public let createdAt: Date
    /// When the text was last replaced; `nil` when the server sent none.
    public let updatedAt: Date?
    /// The cached AI feedback, sent only when it was generated for exactly
    /// this text (W1-BE-NOTEBOOK invariant 19). `nil` means there is none.
    public let feedbackText: String?

    public var id: String { reflectionId }

    /// When the stored text was last written: `updatedAt`, else `createdAt`.
    var lastWritten: Date { updatedAt ?? createdAt }

    public init(
        reflectionId: String,
        bookId: String,
        chapterN: Int,
        text: String,
        createdAt: Date,
        feedbackText: String? = nil,
        exampleId: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.reflectionId = reflectionId
        self.bookId = bookId
        self.chapterN = chapterN
        self.exampleId = exampleId
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.feedbackText = feedbackText
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reflectionId = try c.decode(String.self, forKey: .reflectionId)
        bookId       = try c.decode(String.self, forKey: .bookId)
        chapterN     = try c.decode(Int.self,    forKey: .chapterN)
        exampleId    = try c.decodeIfPresent(String.self, forKey: .exampleId)
        text         = try c.decode(String.self, forKey: .text)
        // Tolerant date (contract-reconciliation trap §5.4): accept an ISO
        // string (via the decoder's date strategy) OR an epoch number
        // (seconds or milliseconds); a missing/undecodable date degrades to
        // `.distantPast` (sorts last) instead of dropping the reflection.
        createdAt = Self.tolerantDate(c, .createdAt) ?? .distantPast
        updatedAt = Self.tolerantDate(c, .updatedAt)
        feedbackText = try c.decodeIfPresent(String.self, forKey: .feedbackText)
    }

    private static func tolerantDate(
        _ c: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys
    ) -> Date? {
        if let date = try? c.decode(Date.self, forKey: key) { return date }
        guard let epoch = try? c.decode(Double.self, forKey: key) else { return nil }
        // Heuristic: > 10^12 means epoch milliseconds.
        return Date(timeIntervalSince1970: epoch > 1e12 ? epoch / 1000 : epoch)
    }

    private enum CodingKeys: String, CodingKey {
        case reflectionId, bookId, chapterN, exampleId, text, createdAt, updatedAt, feedbackText
    }
}

// MARK: - API response envelopes

/// Success envelope for `GET /book/me/reflections/{bookId}/{n}`.
///
/// Decodes the `reflections` array lossily (one malformed item never breaks the
/// rest of the history) and keeps ONE reflection per `exampleId`, the latest
/// written, because the server stores one per example and a re-save replaces
/// it (invariant 2). A missing `reflections` key throws: unknown is not empty.
public struct ReflectionsResponse: Decodable, Sendable {
    public let reflections: [ChapterReflection]

    private enum CodingKeys: String, CodingKey { case reflections }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reflections = Self.onePerExample(try c.decodeLossy(ChapterReflection.self, forKey: .reflections))
    }

    /// `items` in their order, with each `exampleId` kept once: at the position
    /// it first appears, holding its latest-written item.
    static func onePerExample(_ items: [ChapterReflection]) -> [ChapterReflection] {
        var positionByExample: [String: Int] = [:]
        var result: [ChapterReflection] = []
        for item in items {
            guard let exampleId = item.exampleId else {
                result.append(item)
                continue
            }
            if let position = positionByExample[exampleId] {
                if item.lastWritten >= result[position].lastWritten { result[position] = item }
            } else {
                positionByExample[exampleId] = result.count
                result.append(item)
            }
        }
        return result
    }
}

/// Success envelope for `POST /book/me/reflections/{bookId}/{n}`.
///
/// The deployed route (backend-ref `ef6f6a7ee`, `route.ts:136-142`) answers
/// `{awarded, amount, alreadyClaimed, reason, balance}` and stores no text; the
/// W1-BE-NOTEBOOK route (backend base e2326db, `route.ts:177-184`) adds
/// `reflection`, the stored item. Both decode: `reflection` is `nil` when absent
/// or unreadable, and the award only when the response carries both keys.
public struct PostReflectionResponse: Decodable, Sendable {
    public let reflection: ChapterReflection?
    public let award: ReflectionAward?

    private enum CodingKeys: String, CodingKey { case reflection, awarded, amount }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reflection = try? c.decodeIfPresent(ChapterReflection.self, forKey: .reflection)
        let awarded = try? c.decodeIfPresent(Bool.self, forKey: .awarded)
        let amount = try? c.decodeIfPresent(Int.self, forKey: .amount)
        if let awarded, let amount {
            award = ReflectionAward(awarded: awarded, amount: amount)
        } else {
            award = nil
        }
    }
}

/// Success envelope for `POST /book/me/reflections/{bookId}/{n}/feedback`.
public struct ReflectionFeedbackResponse: Codable, Sendable {
    public let feedbackText: String
}

// MARK: - Save outcomes

/// The Insight Points a reflection save earned, exactly as the response said.
public struct ReflectionAward: Sendable, Equatable {
    public let awarded: Bool
    public let amount: Int

    public init(awarded: Bool, amount: Int) {
        self.awarded = awarded
        self.amount = amount
    }
}

/// A save the server refused for good (a final 4xx): never re-queued.
public struct ReflectionSaveRejection: Codable, Sendable, Equatable {
    /// The refusal's code as the client sees it (`AppError.code`).
    public let code: String
    /// The reason to show the reader.
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// What ONE reflection save established, and nothing more (CL-114, invariant 7).
public enum ReflectionSaveOutcome: Sendable, Equatable {
    /// A 2xx carrying `reflection`: the server stored exactly this item.
    case saved(ChapterReflection, award: ReflectionAward?)
    /// A 2xx without `reflection` (the deployed server until W8): the server
    /// answered, but no stored text is confirmed. The item stays on the device
    /// as ``PendingReflectionItem/SyncState/sent`` until a history read
    /// returns its text.
    case sentUnconfirmed(PendingReflectionItem, award: ReflectionAward?)
    /// A final 4xx. Nothing is queued; the caller keeps the draft.
    case rejected(ReflectionSaveRejection)
    /// Offline, a transport failure, a 5xx or an unreadable answer: the item is
    /// queued and retried on a later load. Not saved.
    case pending(PendingReflectionItem)
}

// MARK: - Pending (offline-queued) reflection

/// A reflection the user wrote that the server has not confirmed storing.
///
/// Lives in the account's ``ReflectionOutbox`` (a `Codable` file on disk). Items
/// written before this package carry no `exampleId`; they still decode, are
/// never sent with a guessed id, and are never deleted (invariant 6): they stay
/// listed as not saved, with their text.
public struct PendingReflectionItem: Codable, Sendable, Identifiable, Equatable {
    public let localId: String
    public let bookId: String
    public let chapterN: Int
    /// The chapter example the reflection answers. `nil` only for an item
    /// queued before reflections named their example.
    public let exampleId: String?
    public let text: String
    public let createdAt: Date
    public var syncState: SyncState
    public var serverReflectionId: String?
    public var feedbackState: FeedbackState
    public var feedbackText: String?
    /// Why the server refused this item for good; set with `.rejected`.
    public var rejection: ReflectionSaveRejection?

    public var id: String { localId }

    public enum SyncState: String, Codable, Sendable, Equatable {
        /// Not confirmed to have reached the server. Retried at most once per
        /// load, and only when it names its example.
        case pending
        /// Kept so outboxes written at the base still decode. Nothing writes it
        /// now: a confirmed item leaves the outbox.
        case synced
        /// The server answered 2xx but returned no stored item (the deployed
        /// route stores no text). Not retried; it leaves the outbox once a
        /// history read returns its text, and turns `.pending` again when a
        /// history read succeeds without it.
        case sent
        /// A final refusal of a queued item (see `rejection`). Never retried,
        /// never deleted: the reader still has the text.
        case rejected
    }

    public enum FeedbackState: String, Codable, Sendable, Equatable {
        /// User has not asked for AI feedback.
        case none
        /// User asked for feedback; will be fetched once the reflection is synced.
        case pending
        /// AI feedback was received and is stored in `feedbackText`.
        case received
    }

    public init(
        localId: String = UUID().uuidString,
        bookId: String,
        chapterN: Int,
        exampleId: String? = nil,
        text: String,
        createdAt: Date = Date(),
        syncState: SyncState = .pending,
        serverReflectionId: String? = nil,
        feedbackState: FeedbackState = .none,
        feedbackText: String? = nil,
        rejection: ReflectionSaveRejection? = nil
    ) {
        self.localId = localId
        self.bookId = bookId
        self.chapterN = chapterN
        self.exampleId = exampleId
        self.text = text
        self.createdAt = createdAt
        self.syncState = syncState
        self.serverReflectionId = serverReflectionId
        self.feedbackState = feedbackState
        self.feedbackText = feedbackText
        self.rejection = rejection
    }
}
