// MARK: - JourneyCatalogItem

/// A curated multi-book learning path available in the catalog.
///
/// Returned by `GET /book/books/journeys` as part of ``JourneysListResponse``.
///
/// ## Wire shape (deployed `books/journeys/route.ts:14-29`)
/// Each item is a `JourneyDefinition` (`_lib/types.ts:870-881`) spread with the
/// user's progress: `{journeyId, title, description, category, difficulty,
/// estimatedWeeks, books:[{bookId, order, reason}], badge:{badgeId,name,icon},
/// bonusIP, coverGradient:[start,end], progress?}`. The catalog books carry no
/// title: titles come from the detail route. A value the server did not send
/// stays `nil` (never `0` weeks or `0` points).
public struct JourneyCatalogItem: Codable, Sendable, Identifiable {
    public let journeyId: String
    public let title: String
    public let description: String
    /// The server's `estimatedWeeks`; `nil` when it was not sent.
    public let durationWeeks: Int?
    /// Books in this journey, ordered by their position in the path.
    public let books: [JourneyBookEntry]
    /// The server's `badge`.
    public let completionBadge: JourneyBadge?
    /// The server's `bonusIP` (Insight Points on completion).
    public let bonusFlowPoints: Int?
    /// The server's `coverGradient`.
    public let gradient: JourneyGradient?
    /// The user's progress when the list attached it; `nil` = not started.
    public let progress: JourneyProgress?

    public var id: String { journeyId }

    public init(
        journeyId: String,
        title: String,
        description: String,
        durationWeeks: Int?,
        books: [JourneyBookEntry],
        completionBadge: JourneyBadge?,
        bonusFlowPoints: Int?,
        gradient: JourneyGradient?,
        progress: JourneyProgress? = nil
    ) {
        self.journeyId = journeyId
        self.title = title
        self.description = description
        self.durationWeeks = durationWeeks
        self.books = books
        self.completionBadge = completionBadge
        self.bonusFlowPoints = bonusFlowPoints
        self.gradient = gradient
        self.progress = progress
    }

    private enum CodingKeys: String, CodingKey {
        case journeyId, title, description, estimatedWeeks, books, badge, bonusIP, coverGradient, progress
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        journeyId = try c.decode(String.self, forKey: .journeyId)
        title = try c.decode(String.self, forKey: .title)
        description = c.decodeFirst(String.self, keys: [.description]) ?? ""
        durationWeeks = c.decodeFirst(Int.self, keys: [.estimatedWeeks])
        books = c.contains(.books) ? try c.decodeLossy(JourneyBookEntry.self, forKey: .books) : []
        completionBadge = c.decodeFirst(JourneyBadge.self, keys: [.badge])
        bonusFlowPoints = c.decodeFirst(Int.self, keys: [.bonusIP])
        gradient = c.decodeFirst(JourneyGradient.self, keys: [.coverGradient])
        progress = c.decodeFirst(JourneyProgress.self, keys: [.progress])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(journeyId, forKey: .journeyId)
        try c.encode(title, forKey: .title)
        try c.encode(description, forKey: .description)
        try c.encodeIfPresent(durationWeeks, forKey: .estimatedWeeks)
        try c.encode(books, forKey: .books)
        try c.encodeIfPresent(completionBadge, forKey: .badge)
        try c.encodeIfPresent(bonusFlowPoints, forKey: .bonusIP)
        try c.encodeIfPresent(gradient, forKey: .coverGradient)
        try c.encodeIfPresent(progress, forKey: .progress)
    }
}

// MARK: - JourneyBookEntry

/// A single book entry within a journey, with its ordering and reason.
///
/// The catalog definition sends `{bookId, order, reason}` only; the detail route
/// (`me/journeys/[journeyId]/route.ts:41-52`) adds `title`, `author`,
/// `coverImage`, `category` and `completed`. `title` is `nil` when not sent, and
/// an empty `author` (the server's "unknown") is `nil`.
public struct JourneyBookEntry: Codable, Sendable, Identifiable {
    public let bookId: String
    public let title: String?
    public let author: String?
    public let cover: Cover?
    /// Why this book belongs in the journey, surfaced in the detail view.
    public let reason: String?
    /// 1-based position in the journey sequence.
    public let order: Int
    /// The detail route's per-book `completed`; `nil` when not sent.
    public let completed: Bool?

    public var id: String { bookId }

    public init(
        bookId: String,
        title: String?,
        author: String?,
        cover: Cover?,
        reason: String?,
        order: Int,
        completed: Bool? = nil
    ) {
        self.bookId = bookId
        self.title = title
        self.author = author
        self.cover = cover?.identified(as: bookId)
        self.reason = reason
        self.order = order
        self.completed = completed
    }

    private enum CodingKeys: String, CodingKey { case bookId, title, author, cover, reason, order, completed }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookId = try c.decode(String.self, forKey: .bookId)
        order = try c.decode(Int.self, forKey: .order)
        title = c.decodeFirst(String.self, keys: [.title]).flatMap { $0.isEmpty ? nil : $0 }
        author = c.decodeFirst(String.self, keys: [.author]).flatMap { $0.isEmpty ? nil : $0 }
        cover = c.decodeFirst(Cover.self, keys: [.cover])?.identified(as: bookId)
        reason = c.decodeFirst(String.self, keys: [.reason]).flatMap { $0.isEmpty ? nil : $0 }
        completed = c.decodeFirst(Bool.self, keys: [.completed])
    }
}

// MARK: - JourneyBadge

/// The completion badge awarded when a journey is finished.
public struct JourneyBadge: Codable, Sendable {
    public let badgeId: String
    public let name: String
    public let icon: String?

    public init(badgeId: String, name: String, icon: String?) {
        self.badgeId = badgeId
        self.name = name
        self.icon = icon
    }
}

// MARK: - JourneyGradient

/// A two-stop gradient (hex strings) used for the journey's visual cover.
///
/// The server sends `coverGradient` as a two-element array `["#111111","#222222"]`
/// (`_lib/types.ts:880`); it is encoded back the same way.
public struct JourneyGradient: Codable, Sendable {
    public let startColor: String
    public let endColor: String

    public init(startColor: String, endColor: String) {
        self.startColor = startColor
        self.endColor = endColor
    }

    public init(from decoder: any Decoder) throws {
        let stops = try decoder.singleValueContainer().decode([String].self)
        guard stops.count >= 2 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "coverGradient needs two stops")
            )
        }
        self.init(startColor: stops[0], endColor: stops[1])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode([startColor, endColor])
    }
}

// MARK: - JourneyProgress

/// The user's progress item for one journey (`BookUserJourneyItem`,
/// `_lib/types.ts:856-865`): a raw DynamoDB item, so unknown keys such as
/// `PK`/`SK`/`entity`/`userId` are ignored.
public struct JourneyProgress: Codable, Sendable, Equatable {
    /// 0-based index of the book the user is currently working on.
    public let currentBookIndex: Int
    public let completedBookIds: [String]
    public let startedAt: String?
    public let completedAt: String?

    /// Completion is the server's `completedAt`, never inferred.
    public var isCompleted: Bool { completedAt != nil }

    public init(currentBookIndex: Int, completedBookIds: [String], startedAt: String?, completedAt: String?) {
        self.currentBookIndex = currentBookIndex
        self.completedBookIds = completedBookIds
        self.startedAt = startedAt
        self.completedAt = completedAt
    }

    private enum CodingKeys: String, CodingKey { case currentBookIndex, completedBookIds, startedAt, completedAt }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        currentBookIndex = try c.decode(Int.self, forKey: .currentBookIndex)
        completedBookIds = try c.decode([String].self, forKey: .completedBookIds)
        startedAt = c.decodeFirst(String.self, keys: [.startedAt])
        completedAt = c.decodeFirst(String.self, keys: [.completedAt])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(currentBookIndex, forKey: .currentBookIndex)
        try c.encode(completedBookIds, forKey: .completedBookIds)
        try c.encodeIfPresent(startedAt, forKey: .startedAt)
        try c.encode(completedAt, forKey: .completedAt)
    }
}

// MARK: - UserJourney

/// The current user's view of one journey.
///
/// Decodes both server answers:
/// - `GET /book/me/journeys/{id}` (`route.ts:53-59`): the definition with detail
///   `books` and a NESTED `progress` that is absent when the user has not started
///   (`progress: progress ?? undefined`). Absent progress is "not started", never
///   a decode error.
/// - `POST /book/me/journeys/{id}/start` (`start/route.ts:40`): the FLAT
///   progress item `{userId, journeyId, startedAt, currentBookIndex,
///   completedBookIds, completedAt, …}`.
public struct UserJourney: Codable, Sendable {
    public let journeyId: String
    /// `nil` = the server says the user has not started this journey.
    public let progress: JourneyProgress?
    /// The detail route's books (with titles); empty for the start answer.
    public let books: [JourneyBookEntry]

    public var isStarted: Bool { progress != nil }
    /// 0-based index of the current book; `nil` when not started.
    public var currentBookIndex: Int? { progress?.currentBookIndex }
    public var completedBookIds: [String] { progress?.completedBookIds ?? [] }
    /// `completedAt != nil` (the start answer carries no `isCompleted`).
    public var isCompleted: Bool { progress?.isCompleted ?? false }
    public var startedAt: String? { progress?.startedAt }
    public var completedAt: String? { progress?.completedAt }

    public init(journeyId: String, progress: JourneyProgress?, books: [JourneyBookEntry] = []) {
        self.journeyId = journeyId
        self.progress = progress
        self.books = books
    }

    private enum CodingKeys: String, CodingKey {
        case journeyId, progress, books, startedAt, currentBookIndex
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        journeyId = try c.decode(String.self, forKey: .journeyId)
        if c.contains(.progress), try !c.decodeNil(forKey: .progress) {
            progress = try c.decode(JourneyProgress.self, forKey: .progress)
        } else if c.contains(.startedAt) || c.contains(.currentBookIndex) {
            // The start answer IS the progress item.
            progress = try JourneyProgress(from: decoder)
        } else {
            progress = nil
        }
        books = c.contains(.books) ? try c.decodeLossy(JourneyBookEntry.self, forKey: .books) : []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(journeyId, forKey: .journeyId)
        try c.encodeIfPresent(progress, forKey: .progress)
        try c.encode(books, forKey: .books)
    }
}
