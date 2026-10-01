import Foundation

// MARK: - SeasonalEvent

/// A time-limited event that challenges users to complete chapters for bonus rewards.
///
/// Returned by `GET /book/events/active` (`events/active/route.ts:16-43`) as
/// `{events:[EventDefinition & {participation?}]}`. `EventDefinition`
/// (`_lib/types.ts:1059-1070`) is `{eventId, title, description, startDate,
/// endDate, books, dailyChapterTarget, targetChapters, badge:{badgeId,name,icon},
/// bonusIP}`; the stored item also carries `active` (`EventDefinitionItem`).
/// A field the server did not send stays `nil`: no countdown from an empty date,
/// no "0 chapters" target.
public struct SeasonalEvent: Codable, Sendable, Identifiable {
    public let eventId: String
    public let title: String
    public let description: String?
    /// The server's `startDate` (ISO-8601), verbatim.
    public let startsAt: String?
    /// The server's `endDate` (ISO-8601), verbatim.
    public let endsAt: String?
    /// The server's `targetChapters`.
    public let targetChapters: Int?
    /// The server's `dailyChapterTarget`.
    public let dailyTarget: Int?
    /// The badge awarded on event completion.
    public let badge: BadgeItem?
    /// The server's `bonusIP` (Insight Points on completion).
    public let bonusIp: Int?
    /// The definition's `active` flag; the active feed only serves active events.
    public let isActive: Bool
    /// The user's participation item when they have joined; `nil` = not joined.
    public let participation: EventProgress?

    /// Joined is exactly "the server attached a participation item".
    public var hasJoined: Bool { participation != nil }

    public var id: String { eventId }

    /// `endsAt` parsed with the shared ISO-8601 rules; `nil` when absent or
    /// unparseable (the screen then draws no countdown).
    public var endDate: Date? { endsAt.flatMap(Self.parseDate) }

    public init(
        eventId: String,
        title: String,
        description: String?,
        startsAt: String?,
        endsAt: String?,
        targetChapters: Int?,
        dailyTarget: Int?,
        badge: BadgeItem?,
        bonusIp: Int?,
        isActive: Bool = true,
        participation: EventProgress? = nil
    ) {
        self.eventId = eventId
        self.title = title
        self.description = description
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.targetChapters = targetChapters
        self.dailyTarget = dailyTarget
        self.badge = badge
        self.bonusIp = bonusIp
        self.isActive = isActive
        self.participation = participation
    }

    /// Parses an ISO-8601 instant with and without fractional seconds.
    static func parseDate(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private enum WireKeys: String, CodingKey {
        case eventId, title, description, startDate, endDate
        case targetChapters, dailyChapterTarget, badge, bonusIP
        case active, participation
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        eventId = try c.decode(String.self, forKey: .eventId)
        title = c.decodeFirst(String.self, keys: [.title]) ?? ""
        description = c.decodeFirst(String.self, keys: [.description])
        startsAt = c.decodeFirst(String.self, keys: [.startDate])
        endsAt = c.decodeFirst(String.self, keys: [.endDate])
        targetChapters = c.decodeFirst(Int.self, keys: [.targetChapters])
        dailyTarget = c.decodeFirst(Int.self, keys: [.dailyChapterTarget])
        badge = c.decodeFirst(BadgeItem.self, keys: [.badge])
        bonusIp = c.decodeFirst(Int.self, keys: [.bonusIP])
        // The active feed filters `active !== false` (`route.ts:24-29`), so an
        // absent flag means active; joining is server-validated either way.
        isActive = c.decodeFirst(Bool.self, keys: [.active]) ?? true
        if c.contains(.participation), try !c.decodeNil(forKey: .participation) {
            participation = try c.decode(EventProgress.self, forKey: .participation)
        } else {
            participation = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKeys.self)
        try c.encode(eventId, forKey: .eventId)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(startsAt, forKey: .startDate)
        try c.encodeIfPresent(endsAt, forKey: .endDate)
        try c.encodeIfPresent(targetChapters, forKey: .targetChapters)
        try c.encodeIfPresent(dailyTarget, forKey: .dailyChapterTarget)
        try c.encodeIfPresent(badge, forKey: .badge)
        try c.encodeIfPresent(bonusIp, forKey: .bonusIP)
        try c.encode(isActive, forKey: .active)
        try c.encodeIfPresent(participation, forKey: .participation)
    }
}

// MARK: - EventProgress

/// The authenticated user's participation in a seasonal event: the server's
/// `EventParticipationItem` (`_lib/types.ts:1079-1091`), served as the active
/// feed's `participation`, the join answer's `participation` and the progress
/// answer's `progress`.
///
/// Progress is server-derived (OD-07): the server records chapters itself, and
/// `dailyProgress` is keyed by UTC day (`events-repo.ts:100`).
public struct EventProgress: Codable, Sendable, Equatable {
    public let eventId: String
    /// The server's `totalChaptersCompleted`; `nil` when not sent.
    public let totalChaptersCompleted: Int?
    /// The server's `dailyProgress`: UTC day (`yyyy-MM-dd`) → chapter ids.
    public let dailyProgress: [String: [String]]?
    /// The server's `completed` flag; `nil` when not sent.
    public let completed: Bool?
    /// ISO-8601 timestamp when the user joined.
    public let joinedAt: String?
    /// ISO-8601 timestamp when the event was completed, or `nil` if not yet.
    public let completedAt: String?

    /// Complete only when the server says so (`completed` or a `completedAt`).
    public var isCompleted: Bool { completed == true || completedAt != nil }

    public init(
        eventId: String,
        totalChaptersCompleted: Int?,
        dailyProgress: [String: [String]]?,
        completed: Bool?,
        joinedAt: String?,
        completedAt: String?
    ) {
        self.eventId = eventId
        self.totalChaptersCompleted = totalChaptersCompleted
        self.dailyProgress = dailyProgress
        self.completed = completed
        self.joinedAt = joinedAt
        self.completedAt = completedAt
    }

    /// Chapters the server recorded on the UTC day containing `date`; `nil`
    /// when the server sent no `dailyProgress` at all (unknown, not zero).
    public func chaptersCompleted(onUTCDayOf date: Date) -> Int? {
        guard let dailyProgress else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = utc.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        let key = String(format: "%04d-%02d-%02d", year, month, day)
        return dailyProgress[key]?.count ?? 0
    }

    private enum CodingKeys: String, CodingKey {
        case eventId, totalChaptersCompleted, dailyProgress, completed, joinedAt, completedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try c.decode(String.self, forKey: .eventId)
        totalChaptersCompleted = c.decodeFirst(Int.self, keys: [.totalChaptersCompleted])
        dailyProgress = c.decodeFirst([String: [String]].self, keys: [.dailyProgress])
        completed = c.decodeFirst(Bool.self, keys: [.completed])
        joinedAt = c.decodeFirst(String.self, keys: [.joinedAt])
        completedAt = c.decodeFirst(String.self, keys: [.completedAt])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(eventId, forKey: .eventId)
        try c.encodeIfPresent(totalChaptersCompleted, forKey: .totalChaptersCompleted)
        try c.encodeIfPresent(dailyProgress, forKey: .dailyProgress)
        try c.encodeIfPresent(completed, forKey: .completed)
        try c.encodeIfPresent(joinedAt, forKey: .joinedAt)
        try c.encodeIfPresent(completedAt, forKey: .completedAt)
    }
}

// MARK: - Response wrappers

/// Wraps `GET /book/events/active`.
///
/// The deployed route returns `{events: […]}`; the first event is surfaced
/// (`nil` for an empty list). `{event: {…}|null}` is the canonical cache shape.
/// A body with neither key is a decode failure: the server did not say whether
/// an event is running, and `nil` would claim "none".
public struct ActiveEventResponse: Codable, Sendable {
    public let event: SeasonalEvent?

    public init(event: SeasonalEvent?) {
        self.event = event
    }

    private enum CodingKeys: String, CodingKey { case event, events }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.event) {
            self.event = try container.decodeIfPresent(SeasonalEvent.self, forKey: .event)
        } else {
            self.event = try container.decodeLossy(SeasonalEvent.self, forKey: .events).first
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(event, forKey: .event)
    }
}

/// Wraps `GET /book/me/events/{id}/progress` (`progress/route.ts:12-25`):
/// `{progress: EventParticipationItem}`; a 404 `not_joined` means "not joined".
public struct EventProgressResponse: Codable, Sendable {
    public let progress: EventProgress

    public init(progress: EventProgress) {
        self.progress = progress
    }
}

/// Wraps `POST /book/me/events/{id}/join` (`join/route.ts:13-42`):
/// `{participation: EventParticipationItem, isNew: Bool}`.
public struct JoinEventResponse: Codable, Sendable {
    public let participation: EventProgress
    /// `false` when the user had already joined (the existing item is returned).
    public let isNew: Bool?

    public init(participation: EventProgress, isNew: Bool?) {
        self.participation = participation
        self.isNew = isNew
    }
}
