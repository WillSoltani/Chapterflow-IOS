import Foundation

// MARK: - CommitmentOutcome

/// The user's self-reported outcome after the follow-up window.
///
/// Server-evolution contract: unrecognised raw values decode to `.unknown(rawValue)`
/// instead of throwing. Views treat `.unknown` the same as no outcome.
public enum CommitmentOutcome: Sendable, Equatable, Hashable {
    case helped
    case partly
    case didnt
    /// A value the client does not recognise. Treat as no outcome; never crash.
    case unknown(String)
}

extension CommitmentOutcome: RawRepresentable {
    public var rawValue: String {
        switch self {
        case .helped:         return "helped"
        case .partly:         return "partly"
        case .didnt:          return "didnt"
        case .unknown(let s): return s
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "helped": self = .helped
        case "partly": self = .partly
        case "didnt":  self = .didnt
        default:       self = .unknown(rawValue)
        }
    }
}

extension CommitmentOutcome: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = CommitmentOutcome(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension CommitmentOutcome: CaseIterable {
    public static var allCases: [CommitmentOutcome] { [.helped, .partly, .didnt] }
}

// MARK: - CommitmentStatus

/// Server-side lifecycle state of a commitment. The deployed vocabulary is
/// `active | completed | skipped | expired` (`_lib/types.ts` `CommitmentStatus`,
/// `me/commitments/route.ts:91`).
///
/// `.done` is the server's `completed` (the follow-up reflection was submitted).
/// The case keeps its older name so existing call sites stay source-compatible;
/// it encodes as `"completed"`. A skipped or expired commitment is its own case
/// and is never shown as active.
public enum CommitmentStatus: Sendable, Equatable, Hashable {
    case active
    /// The server's `completed`.
    case done
    /// The user chose "skip" at follow-up.
    case skipped
    /// The follow-up window passed without a reflection.
    case expired
    /// A value the client does not recognise. Rendered as unknown, never as active.
    case unknown(String)
}

extension CommitmentStatus: RawRepresentable {
    public var rawValue: String {
        switch self {
        case .active:         return "active"
        case .done:           return "completed"
        case .skipped:        return "skipped"
        case .expired:        return "expired"
        case .unknown(let s): return s
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "active":            self = .active
        case "completed", "done": self = .done
        case "skipped":           self = .skipped
        case "expired":           self = .expired
        default:                  self = .unknown(rawValue)
        }
    }
}

extension CommitmentStatus: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = CommitmentStatus(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension CommitmentStatus: CaseIterable {
    public static var allCases: [CommitmentStatus] { [.active, .done, .skipped, .expired] }
}

// MARK: - Commitment

/// An if-then implementation plan the user creates after completing a chapter.
///
/// Returned by `GET /book/me/commitments` (the only read: there is no item GET),
/// `POST /book/me/commitments` and `PATCH /book/me/commitments/{id}`.
public struct Commitment: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let bookId: String
    public let chapterId: String
    /// The plan text. For a deployed item this is the whole `ifThenPlan`
    /// (``thenStatement`` is then empty); prefer ``plan`` for display.
    public let ifStatement: String
    /// The intended action, only for an item that carried split parts.
    public let thenStatement: String
    /// When the follow-up reminder fires and reflection is due.
    public let followUpDate: Date
    public let status: CommitmentStatus
    /// The user's self-reported outcome after the follow-up. `nil` until submitted.
    public let outcome: CommitmentOutcome?
    /// Free-text reflection submitted at follow-up. `nil` until submitted.
    public let reflection: String?
    public let createdAt: Date
    /// The server's `chapterNumber`; `nil` when the item did not carry one.
    public let chapterNumber: Int?
    /// The server's `ifThenPlan`, verbatim.
    public let ifThenPlan: String?
    /// The server's `followUpDays` (3 or 7).
    public let followUpDays: Int?

    /// The one plan string to show: the server's `ifThenPlan` verbatim. Only an
    /// item built from split parts (never a server item) shows them side by side.
    public var plan: String {
        if let ifThenPlan, !ifThenPlan.isEmpty { return ifThenPlan }
        return [ifStatement, thenStatement].filter { !$0.isEmpty }.joined(separator: " ")
    }

    public init(
        id: String,
        bookId: String,
        chapterId: String,
        ifStatement: String,
        thenStatement: String,
        followUpDate: Date,
        status: CommitmentStatus,
        outcome: CommitmentOutcome?,
        reflection: String?,
        createdAt: Date,
        chapterNumber: Int? = nil,
        ifThenPlan: String? = nil,
        followUpDays: Int? = nil
    ) {
        self.id = id
        self.bookId = bookId
        self.chapterId = chapterId
        self.ifStatement = ifStatement
        self.thenStatement = thenStatement
        self.followUpDate = followUpDate
        self.status = status
        self.outcome = outcome
        self.reflection = reflection
        self.createdAt = createdAt
        self.chapterNumber = chapterNumber
        self.ifThenPlan = ifThenPlan
        self.followUpDays = followUpDays
    }

    // MARK: - Wire-shape tolerance (contract reconciliation)
    // Deployed commitment items (`BookUserCommitmentItem`, `_lib/types.ts:821-838`)
    // are shaped {commitmentId, bookId, chapterNumber, ifThenPlan, commitDate,
    // followUpDate, followUpDays, status, followThroughReflection, outcome?,
    // createdAt, …}: the plan is ONE string and the chapter reference is a
    // number (the chapterId is derived as "<bookId>-chNN", matching the
    // manifest's id scheme).

    private enum WireKeys: String, CodingKey {
        case id, commitmentId
        case bookId, chapterId, chapterNumber
        case ifStatement, thenStatement, ifThenPlan
        case followUpDate, followUpDays, status, outcome
        case reflection, followThroughReflection
        case createdAt, commitDate
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        id = try c.decodeRequiredFirst(String.self, keys: [.id, .commitmentId])
        // Always sent: the route returns the stored items whole
        // (`me/commitments/route.ts:129-130`, `_lib/types.ts:831` @ f6c776d). A
        // commitment without its book is not one on book "", it fails the item (V5-01).
        bookId = try c.decodeRequiredFirst(String.self, keys: [.bookId])
        chapterNumber = c.decodeFirst(Int.self, keys: [.chapterNumber])
        if let explicit = c.decodeFirst(String.self, keys: [.chapterId]) {
            chapterId = explicit
        } else if let number = chapterNumber, !bookId.isEmpty {
            chapterId = String(format: "%@-ch%02d", bookId, number)
        } else {
            chapterId = ""
        }
        ifThenPlan = c.decodeFirst(String.self, keys: [.ifThenPlan])
        if let ifPart = c.decodeFirst(String.self, keys: [.ifStatement]) {
            ifStatement = ifPart
            thenStatement = c.decodeFirst(String.self, keys: [.thenStatement]) ?? ""
        } else {
            // Deployed shape carries one combined "If …, then …" plan string.
            ifStatement = ifThenPlan ?? ""
            thenStatement = ""
        }
        followUpDays = c.decodeFirst(Int.self, keys: [.followUpDays])
        // A user-authored commitment must never be silently dropped over an
        // unparseable date (red-team finding): degrade to .distantFuture —
        // listed but its reminder never fires — instead of losing the item.
        followUpDate = c.decodeFirst(Date.self, keys: [.followUpDate]) ?? .distantFuture
        status = c.decodeFirst(CommitmentStatus.self, keys: [.status]) ?? .unknown("")
        outcome = c.decodeFirst(CommitmentOutcome.self, keys: [.outcome])
        reflection = c.decodeFirst(String.self, keys: [.reflection, .followThroughReflection])
        if let created = c.decodeFirst(Date.self, keys: [.createdAt, .commitDate]) {
            createdAt = created
        } else {
            createdAt = .distantPast
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(bookId, forKey: .bookId)
        try c.encode(chapterId, forKey: .chapterId)
        try c.encodeIfPresent(chapterNumber, forKey: .chapterNumber)
        try c.encode(ifStatement, forKey: .ifStatement)
        try c.encode(thenStatement, forKey: .thenStatement)
        try c.encodeIfPresent(ifThenPlan, forKey: .ifThenPlan)
        try c.encode(followUpDate, forKey: .followUpDate)
        try c.encodeIfPresent(followUpDays, forKey: .followUpDays)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(outcome, forKey: .outcome)
        try c.encodeIfPresent(reflection, forKey: .reflection)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

// MARK: - Response wrappers

/// `GET /book/me/commitments` → `{commitments:[BookUserCommitmentItem]}`
/// (`me/commitments/route.ts:83-97`). Lossy per item; a body without the key is
/// a decode failure, never "no commitments".
public struct CommitmentsResponse: Codable, Sendable {
    public let commitments: [Commitment]

    public init(commitments: [Commitment]) {
        self.commitments = commitments
    }

    private enum CodingKeys: String, CodingKey { case commitments }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.commitments = try container.decodeLossy(Commitment.self, forKey: .commitments)
    }
}

/// `POST /book/me/commitments` → `{commitment, created:true}` (`route.ts:79`);
/// `PATCH /book/me/commitments/{id}` → `{commitment, ipAwarded, balance}` for
/// "complete" (`[commitmentId]/route.ts:130-134`) or `{commitment, ipAwarded:0}`
/// for "skip" (`:159`).
public struct CommitmentResponse: Codable, Sendable {
    public let commitment: Commitment
    public let created: Bool?
    public let ipAwarded: Int?
    /// The server's Insight Points balance after a completed follow-up.
    public let balance: Int?

    public init(commitment: Commitment, created: Bool? = nil, ipAwarded: Int? = nil, balance: Int? = nil) {
        self.commitment = commitment
        self.created = created
        self.ipAwarded = ipAwarded
        self.balance = balance
    }
}
