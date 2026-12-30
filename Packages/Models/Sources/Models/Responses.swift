/// Top-level response wrappers matching the API's success envelope shapes.
/// Success bodies are raw JSON objects, not nested under a generic wrapper.

/// Decodes the `books` array lossily — one malformed book is dropped and
/// logged while the rest of the catalog survives.
public struct CatalogResponse: Codable, Sendable {
    public let books: [BookCatalogItem]

    private enum CodingKeys: String, CodingKey { case books }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.books = try container.decodeLossy(BookCatalogItem.self, forKey: .books)
    }
}

// MARK: - Library

/// Per-book reading progress summary for the Home "Continue Reading" rail.
/// Returned by `GET /book/me/progress`.
///
/// ## Wire-shape tolerance (contract reconciliation)
/// The deployed route's entries carry `completedChapters` (an array of chapter
/// numbers, from which the count is derived), no `totalChapters`, and
/// `lastOpenedAt`/`lastActiveAt`/`updatedAt` instead of `lastReadAt`. All are
/// accepted; encoding stays canonical.
public struct ProgressOverviewItem: Codable, Sendable, Identifiable {
    public let bookId: String
    public let currentChapterNumber: Int
    /// The chapter total this row carried, or `nil` when it carried none. The
    /// deployed `GET /book/me/progress` rows never send one
    /// (`me/progress/route.ts:42-52` @ f6c776d), so absent is the normal deployed
    /// state and it stays absent: it is never stored, cached or re-encoded as a
    /// measured 0 (V5-01).
    private let reportedTotalChapters: Int?
    /// 0 when the server omits totals (deployed shape) — join with the
    /// catalog's `chapterCount` for display fractions in that case. 0 means
    /// **unknown**, not "no chapters": display code reads
    /// ``knownTotalChapters`` so an unknown total is never drawn as "of 0".
    public var totalChapters: Int { reportedTotalChapters ?? 0 }
    public let completedChapterCount: Int
    /// ISO-8601 timestamp of the user's last reading session for this book.
    public let lastReadAt: String?

    public var id: String { bookId }

    /// The chapter total, or `nil` when nobody measured it. The deployed
    /// `GET /book/me/progress` rows carry no `totalChapters`
    /// (`me/progress/route.ts:40-53`), so unless something filled it in (the
    /// catalog's `chapterCount`) the total is unknown, and unknown is not 0.
    public var knownTotalChapters: Int? { reportedTotalChapters.flatMap { $0 > 0 ? $0 : nil } }

    /// ``knownTotalChapters``, else `totalChapterHint` (the catalog's
    /// `chapterCount`) when it is a real count, else `nil`. A hint below the
    /// chapters this reader finished is out of date, so it is no count either.
    public func knownTotalChapters(totalChapterHint: Int?) -> Int? {
        knownTotalChapters ?? totalChapterHint.flatMap { $0 > 0 && $0 >= completedChapterCount ? $0 : nil }
    }

    /// ``completionFraction`` when a total is known from this row or from
    /// `totalChapterHint` (the catalog's `chapterCount`), else `nil`: a fraction
    /// over an unknown total would be a made-up 0%.
    public func knownCompletionFraction(totalChapterHint: Int?) -> Double? {
        if knownTotalChapters != nil { return completionFraction }
        guard let total = knownTotalChapters(totalChapterHint: totalChapterHint) else { return nil }
        return completionFraction(totalChapterHint: total)
    }

    /// 0…1 fraction of chapters completed.
    public var completionFraction: Double {
        guard totalChapters > 0 else { return 0 }
        return Double(completedChapterCount) / Double(totalChapters)
    }

    /// Like `completionFraction`, but falls back to `totalChapterHint`
    /// (e.g. the catalog's `chapterCount`) when the server omitted totals.
    public func completionFraction(totalChapterHint: Int?) -> Double {
        let total = totalChapters > 0 ? totalChapters : (totalChapterHint ?? 0)
        guard total > 0 else { return 0 }
        return min(1, Double(completedChapterCount) / Double(total))
    }

    public init(
        bookId: String,
        currentChapterNumber: Int,
        totalChapters: Int,
        completedChapterCount: Int,
        lastReadAt: String?
    ) {
        self.bookId = bookId
        self.currentChapterNumber = currentChapterNumber
        self.reportedTotalChapters = totalChapters
        self.completedChapterCount = completedChapterCount
        self.lastReadAt = lastReadAt
    }

    private enum WireKeys: String, CodingKey {
        case bookId
        case currentChapterNumber, totalChapters
        case completedChapterCount, completedChapters
        case lastReadAt, lastOpenedAt, lastActiveAt, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        bookId = try c.decodeRequiredFirst(String.self, keys: [.bookId])
        // Always sent (`me/progress/route.ts:45` @ f6c776d): a row without a
        // cursor is not "at chapter 1", it fails the row (V5-01).
        currentChapterNumber = try c.decodeRequiredFirst(Int.self, keys: [.currentChapterNumber])
        // Never sent by the deployed route: absent or mistyped is unknown (V5-01).
        reportedTotalChapters = c.decodeFirst(Int.self, keys: [.totalChapters])
        if let count = c.decodeFirst(Int.self, keys: [.completedChapterCount]) {
            completedChapterCount = count
        } else if let completed = c.decodeFirst([Int].self, keys: [.completedChapters]) {
            completedChapterCount = completed.count
        } else {
            completedChapterCount = 0
        }
        lastReadAt = c.decodeFirst(
            String.self, keys: [.lastReadAt, .lastOpenedAt, .lastActiveAt, .updatedAt])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKeys.self)
        try c.encode(bookId, forKey: .bookId)
        try c.encode(currentChapterNumber, forKey: .currentChapterNumber)
        try c.encodeIfPresent(reportedTotalChapters, forKey: .totalChapters)
        try c.encode(completedChapterCount, forKey: .completedChapterCount)
        try c.encodeIfPresent(lastReadAt, forKey: .lastReadAt)
    }
}

/// Response wrapper for `GET /book/me/progress`.
/// Decodes the array lossily — one malformed item is dropped and logged while
/// the rest of the collection survives.
///
/// ## Wire-shape tolerance (contract reconciliation)
/// The deployed route returns `{"summary": …, "books": […]}`; the canonical
/// shape is `{"progress": […]}`. Both decode; encoding stays canonical. A body
/// with neither key is not a reader with no books: it fails to decode (H4,
/// CR2-…-05), since the deployed route sends `books` on its one success path
/// (`me/progress/route.ts:40-42` at `ef6f6a7ee`).
public struct ProgressOverviewResponse: Codable, Sendable {
    public let progress: [ProgressOverviewItem]

    public init(progress: [ProgressOverviewItem]) {
        self.progress = progress
    }

    private enum CodingKeys: String, CodingKey { case progress, books }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.progress) {
            self.progress = try container.decodeLossy(ProgressOverviewItem.self, forKey: .progress)
        } else {
            self.progress = try container.decodeLossy(ProgressOverviewItem.self, forKey: .books)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(progress, forKey: .progress)
    }
}

/// Saved (bookmarked) book IDs for the current user.
/// Returned by `GET /book/me/saved` and `POST /book/me/saved`.
///
/// ## Wire-shape tolerance (contract reconciliation)
/// The deployed route responds `{"saved": [{"bookId": …, …}], "savedBookIds": […]}`
/// (`savedBookIds` was added 2026-07-11; before that the route sent only
/// `saved`, and the strict decode of it errored Home/Library on device).
/// Canonical `savedBookIds` wins when present; otherwise the ids derive from
/// `saved[].bookId` (lossily — rows without a bookId are dropped); a body with
/// neither key decodes as empty. Encoding stays canonical.
public struct SavedBooksResponse: Codable, Sendable {
    public let savedBookIds: [String]

    public init(savedBookIds: [String]) {
        self.savedBookIds = savedBookIds
    }

    private enum CodingKeys: String, CodingKey { case savedBookIds, saved }

    private struct SavedRow: Decodable {
        let bookId: String?
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let ids = container.decodeFirst([String].self, keys: [.savedBookIds]) {
            self.savedBookIds = ids
        } else if let rows = container.decodeFirst(LossyArray<SavedRow>.self, keys: [.saved]) {
            self.savedBookIds = rows.elements.compactMap { $0.bookId }
        } else {
            self.savedBookIds = []
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(savedBookIds, forKey: .savedBookIds)
    }
}

public struct ChapterResponse: Codable, Sendable {
    public let chapter: Chapter
    public let progress: BookProgress

    public init(chapter: Chapter, progress: BookProgress) {
        self.chapter = chapter
        self.progress = progress
    }
}

public struct QuizResponse: Codable, Sendable {
    public let quiz: QuizClientSession
    public let progress: BookProgress

    public init(quiz: QuizClientSession, progress: BookProgress) {
        self.quiz = quiz
        self.progress = progress
    }
}

/// The entitlement is authority and decodes strictly. The paywall only decorates
/// the upgrade screen, so one that cannot be read is `nil` and never costs the
/// reader the plan beside it.
public struct EntitlementResponse: Codable, Sendable {
    public let entitlement: Entitlement
    public let paywall: Paywall?

    private enum CodingKeys: String, CodingKey { case entitlement, paywall }

    public init(entitlement: Entitlement, paywall: Paywall?) {
        self.entitlement = entitlement
        self.paywall = paywall
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entitlement = try container.decode(Entitlement.self, forKey: .entitlement)
        paywall = container.decodeFirst(Paywall.self, keys: [.paywall])
    }
}

public struct BookStateResponseEnvelope: Codable, Sendable {
    public let state: BookUserBookState
    public let applicationStates: [String: ChapterApplicationState]?
}

// MARK: - Flow-Points Shop

/// Response wrapper for `GET /book/me/shop` (`me/shop/route.ts:57-94`).
///
/// Decodes `items` lossily so one malformed shop item never corrupts the list;
/// an item of an unknown `type` still decodes (``ShopItemKind/unknown(_:)``).
/// A body with no `items` key is a decode failure, not an empty shop.
/// `giftAFriend` is deliberately NOT decoded: gift creation is cut for v1
/// (OD-11) and nothing on iOS may offer it.
public struct ShopResponse: Codable, Sendable {
    public let items: [ShopItem]
    /// The server's balance at the time of this answer, when sent.
    public let balance: Int?
    /// The tier the server gated `meetsTierGate` against, when sent.
    public let currentTier: TierKey?

    public init(items: [ShopItem], balance: Int? = nil, currentTier: TierKey? = nil) {
        self.items = items
        self.balance = balance
        self.currentTier = currentTier
    }

    private enum CodingKeys: String, CodingKey { case items, balance, currentTier }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.items = try container.decodeLossy(ShopItem.self, forKey: .items)
        self.balance = container.decodeFirst(Int.self, keys: [.balance])
        self.currentTier = container.decodeFirst(TierKey.self, keys: [.currentTier])
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(items, forKey: .items)
        try container.encodeIfPresent(balance, forKey: .balance)
        try container.encodeIfPresent(currentTier, forKey: .currentTier)
    }
}

// MARK: - Journeys

/// Response from `GET /book/books/journeys` (`books/journeys/route.ts:14-29`:
/// `{journeys:[JourneyDefinition & {progress?}]}`).
/// Decodes the `journeys` array lossily — one malformed journey is dropped and
/// logged while the rest of the collection survives. A body without the
/// `journeys` key is a decode failure, never an empty catalog.
public struct JourneysListResponse: Codable, Sendable {
    public let journeys: [JourneyCatalogItem]

    public init(journeys: [JourneyCatalogItem]) {
        self.journeys = journeys
    }

    private enum CodingKeys: String, CodingKey { case journeys }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.journeys = try container.decodeLossy(JourneyCatalogItem.self, forKey: .journeys)
    }
}

/// Response from `GET /book/me/journeys/{id}` (`{journey}` with nested optional
/// `progress`) and `POST /book/me/journeys/{id}/start` (`{journey:<flat
/// progress item>, started:true}`, `start/route.ts:40`). ``UserJourney`` reads
/// both journey shapes.
public struct UserJourneyResponse: Codable, Sendable {
    public let journey: UserJourney
    /// `true` on the start answer; `nil` on the detail answer.
    public let started: Bool?

    public init(journey: UserJourney, started: Bool? = nil) {
        self.journey = journey
        self.started = started
    }
}

/// Response from `POST /book/me/flow-points/redeem`
/// (`me/flow-points/redeem/route.ts:123-128`): `{ok, rewardId, balance, message}`.
///
/// The server is authoritative: reflect this state in the UI, never grant locally.
public struct RedeemFlowPointsResponse: Codable, Sendable {
    public let ok: Bool?
    public let rewardId: String?
    /// The server's balance after the redemption.
    public let balance: Int
    public let message: String?

    public init(ok: Bool? = true, rewardId: String?, balance: Int, message: String? = nil) {
        self.ok = ok
        self.rewardId = rewardId
        self.balance = balance
        self.message = message
    }
}
