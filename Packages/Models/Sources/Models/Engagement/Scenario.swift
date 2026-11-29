import Foundation

// MARK: - ScenarioScope

/// The real-world context the user chose for their application scenario.
///
/// Server-evolution contract: unknown values decode to `.unknown(rawValue)`.
public enum ScenarioScope: Sendable, Equatable, Hashable, CaseIterable {
    case work
    case school
    case personal
    case unknown(String)

    public static var allCases: [ScenarioScope] { [.work, .school, .personal] }
}

extension ScenarioScope: RawRepresentable {
    public var rawValue: String {
        switch self {
        case .work:          return "work"
        case .school:        return "school"
        case .personal:      return "personal"
        case .unknown(let s): return s
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "work":     self = .work
        case "school":   self = .school
        case "personal": self = .personal
        default:         self = .unknown(rawValue)
        }
    }
}

extension ScenarioScope: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = ScenarioScope(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - ScenarioStatus

/// The AI + moderation status for a submitted scenario.
///
/// Server-evolution contract: unknown values decode to `.unknown(rawValue)`.
public enum ScenarioStatus: Sendable, Equatable, Hashable {
    case pending
    case approved
    case rejected
    case unknown(String)
}

extension ScenarioStatus: RawRepresentable {
    public var rawValue: String {
        switch self {
        case .pending:        return "pending"
        case .approved:       return "approved"
        case .rejected:       return "rejected"
        case .unknown(let s): return s
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "pending":  self = .pending
        case "approved": self = .approved
        case "rejected": self = .rejected
        default:         self = .unknown(rawValue)
        }
    }
}

extension ScenarioStatus: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = ScenarioStatus(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - UserScenario

/// A scenario the authenticated user submitted for a chapter.
///
/// Returned by `GET /book/me/books/{bookId}/chapters/{n}/scenarios`
/// and `POST /book/me/books/{bookId}/chapters/{n}/scenarios`.
public struct UserScenario: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    /// The book the body named, or `nil` when it named none. The deployed list
    /// and submit projections never send it (`…/scenarios/route.ts:130-141,
    /// :428-438` @ f6c776d): the request path implies it, so absent is unknown to
    /// this value, never "" (V5-01).
    public let bookId: String?
    /// The chapter the body named, or `nil` (same projections): never chapter 0.
    public let chapterNumber: Int?
    public let title: String
    public let scenario: String
    public let whatToDo: String
    public let whyItMatters: String
    public let scope: ScenarioScope
    public let status: ScenarioStatus
    /// Flow-points awarded by the server on approval. `nil` until approved.
    public let pointsAwarded: Int?
    public let createdAt: Date

    public init(
        id: String,
        bookId: String?,
        chapterNumber: Int?,
        title: String,
        scenario: String,
        whatToDo: String,
        whyItMatters: String,
        scope: ScenarioScope,
        status: ScenarioStatus,
        pointsAwarded: Int?,
        createdAt: Date
    ) {
        self.id = id
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.title = title
        self.scenario = scenario
        self.whatToDo = whatToDo
        self.whyItMatters = whyItMatters
        self.scope = scope
        self.status = status
        self.pointsAwarded = pointsAwarded
        self.createdAt = createdAt
    }

    // MARK: - Wire-shape tolerance (contract reconciliation)
    // Deployed submissions are keyed `submissionId`; their list and submit
    // projections never send bookId/chapterNumber (implied by the request path),
    // which therefore decode as `nil`, and may omit dates.

    private enum WireKeys: String, CodingKey {
        case id, submissionId
        case bookId, chapterNumber, title, scenario, whatToDo, whyItMatters
        case scope, status, pointsAwarded, createdAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        id = try c.decodeRequiredFirst(String.self, keys: [.id, .submissionId])
        bookId = c.decodeFirst(String.self, keys: [.bookId])
        chapterNumber = c.decodeFirst(Int.self, keys: [.chapterNumber])
        title = c.decodeFirst(String.self, keys: [.title]) ?? ""
        scenario = c.decodeFirst(String.self, keys: [.scenario]) ?? ""
        whatToDo = c.decodeFirst(String.self, keys: [.whatToDo]) ?? ""
        whyItMatters = c.decodeFirst(String.self, keys: [.whyItMatters]) ?? ""
        scope = c.decodeFirst(ScenarioScope.self, keys: [.scope]) ?? .unknown("")
        status = c.decodeFirst(ScenarioStatus.self, keys: [.status]) ?? .unknown("")
        pointsAwarded = c.decodeFirst(Int.self, keys: [.pointsAwarded])
        createdAt = c.decodeFirst(Date.self, keys: [.createdAt]) ?? .distantPast
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(bookId, forKey: .bookId)
        try c.encodeIfPresent(chapterNumber, forKey: .chapterNumber)
        try c.encode(title, forKey: .title)
        try c.encode(scenario, forKey: .scenario)
        try c.encode(whatToDo, forKey: .whatToDo)
        try c.encode(whyItMatters, forKey: .whyItMatters)
        try c.encode(scope, forKey: .scope)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(pointsAwarded, forKey: .pointsAwarded)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

// MARK: - CommunityScenario

/// An approved community scenario for a chapter — shown as inspiration.
///
/// Only present if the server exposes them in the response.
public struct CommunityScenario: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public let scenario: String
    public let whatToDo: String
    public let whyItMatters: String
    public let scope: ScenarioScope
    /// Display name for the author. May be anonymous.
    public let authorName: String?
    public let createdAt: Date

    public init(
        id: String,
        title: String,
        scenario: String,
        whatToDo: String,
        whyItMatters: String,
        scope: ScenarioScope,
        authorName: String?,
        createdAt: Date
    ) {
        self.id = id
        self.title = title
        self.scenario = scenario
        self.whatToDo = whatToDo
        self.whyItMatters = whyItMatters
        self.scope = scope
        self.authorName = authorName
        self.createdAt = createdAt
    }

    // MARK: - Wire-shape tolerance (contract reconciliation)
    // Deployed `approvedScenarios` entries carry no author/date fields.

    private enum WireKeys: String, CodingKey {
        case id, title, scenario, whatToDo, whyItMatters, scope, authorName, createdAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        id = try c.decodeRequiredFirst(String.self, keys: [.id])
        title = c.decodeFirst(String.self, keys: [.title]) ?? ""
        scenario = c.decodeFirst(String.self, keys: [.scenario]) ?? ""
        whatToDo = c.decodeFirst(String.self, keys: [.whatToDo]) ?? ""
        whyItMatters = c.decodeFirst(String.self, keys: [.whyItMatters]) ?? ""
        scope = c.decodeFirst(ScenarioScope.self, keys: [.scope]) ?? .unknown("")
        authorName = c.decodeFirst(String.self, keys: [.authorName])
        createdAt = c.decodeFirst(Date.self, keys: [.createdAt]) ?? .distantPast
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(scenario, forKey: .scenario)
        try c.encode(whatToDo, forKey: .whatToDo)
        try c.encode(whyItMatters, forKey: .whyItMatters)
        try c.encode(scope, forKey: .scope)
        try c.encodeIfPresent(authorName, forKey: .authorName)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

// MARK: - Response wrappers

/// Response for `GET /book/me/books/{bookId}/chapters/{n}/scenarios`.
///
/// ## Wire-shape tolerance (contract reconciliation)
/// The deployed route keys the lists `mySubmissions` and `approvedScenarios`;
/// the canonical shape is `scenarios`/`community`. Both decode.
public struct ScenariosResponse: Codable, Sendable {
    public let scenarios: [UserScenario]
    /// Community scenarios may not be present on all server versions.
    public let community: [CommunityScenario]

    public init(scenarios: [UserScenario], community: [CommunityScenario]) {
        self.scenarios = scenarios
        self.community = community
    }

    private enum CodingKeys: String, CodingKey {
        case scenarios, mySubmissions
        case community, approvedScenarios
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.scenarios) {
            self.scenarios = try container.decodeLossy(UserScenario.self, forKey: .scenarios)
        } else {
            // Always sent by the deployed list (`…/scenarios/route.ts:130` @ f6c776d):
            // a body without it is not "you submitted nothing" (V5-01).
            self.scenarios = try container.decodeLossy(UserScenario.self, forKey: .mySubmissions)
        }
        self.community = (try? container.decodeLossy(CommunityScenario.self, forKey: .community))
            ?? (try? container.decodeLossy(CommunityScenario.self, forKey: .approvedScenarios))
            ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scenarios, forKey: .scenarios)
        try container.encode(community, forKey: .community)
    }
}

/// Response for `POST /book/me/books/{bookId}/chapters/{n}/scenarios`
/// (`scenarios/route.ts:427-440`): `{submission:{submissionId, title, scenario,
/// whatToDo, whyItMatters, scope, status, createdAt, reviewNotes?}, points}`.
///
/// `points` is the user's Insight Points total after the submission, not an
/// award. A 2xx whose body does not decode is still an accepted submission: the
/// caller records it as "submitted, details unavailable" and refetches.
public struct ScenarioResponse: Codable, Sendable {
    public let submission: UserScenario
    public let points: Int?

    public init(submission: UserScenario, points: Int? = nil) {
        self.submission = submission
        self.points = points
    }
}

// MARK: - ScenarioBounds

/// The POST route's field bounds (`scenarios/route.ts:167-184`, `requireString`
/// in `_lib/http.ts:328-346`): trimmed UTF-16 lengths, exactly what the server
/// measures. `scope` must be work, school or personal (`route.ts:78-84`).
public enum ScenarioBounds {
    public static let title = 6...160
    public static let scenario = 40...2500
    public static let whatToDo = 20...2500
    public static let whyItMatters = 20...2500

    /// The server's length of `text` (trimmed UTF-16 code units).
    public static func serverLength(_ text: String) -> Int {
        text.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count
    }

    public static func fits(_ text: String, _ bounds: ClosedRange<Int>) -> Bool {
        bounds.contains(serverLength(text))
    }
}
