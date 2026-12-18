import Foundation

// `GET /book/books/{bookId}/chapters/{n}/audio?mode=plan` — registry
// `audio-plan.get`. The deployed route answers with the RAW plan
// (`audio/route.ts:549`, `JSON.stringify(result.plan)`), whose shape is
// `AudioPlan` / `AudioPlanSegment` in `audio-narration-core.ts:537-561`
// (backend `ef6f6a7ee`). Both production consumers — `LiveAudioRepository`
// (listening) and the download audio phase — decode ``AudioNarrationPlan``
// directly. Pinned by `AudioNarrationPlanContractTests` against the deployed
// bytes; drift ledger `audio-plan.get` [response_envelope] and
// [response_field], both closed.

/// The role a segment plays in the chapter narrative — the wire key `type`.
///
/// Every value of the deployed `PlanSegmentType` union
/// (`audio-narration-core.ts:62-72`) has its own case, and any other string
/// decodes to `.unknown(raw)` instead of throwing. ``rawValue`` always gives
/// back the exact wire string, so no value is relabelled as a different role.
/// Every `switch` must handle `.unknown` explicitly.
public enum AudioSegmentKind: Codable, Sendable, Equatable, Hashable {
    case userGreeting
    case greeting
    case bookIntro
    case score
    case chapterNumber
    case summary
    case transition
    case takeaways
    case recap
    case closing
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "userGreeting":  self = .userGreeting
        case "greeting":      self = .greeting
        case "bookIntro":     self = .bookIntro
        case "score":         self = .score
        case "chapterNumber": self = .chapterNumber
        case "summary":       self = .summary
        case "transition":    self = .transition
        case "takeaways":     self = .takeaways
        case "recap":         self = .recap
        case "closing":       self = .closing
        default:              self = .unknown(rawValue)
        }
    }

    /// The exact wire string this role was decoded from.
    public var rawValue: String {
        switch self {
        case .userGreeting:     return "userGreeting"
        case .greeting:         return "greeting"
        case .bookIntro:        return "bookIntro"
        case .score:            return "score"
        case .chapterNumber:    return "chapterNumber"
        case .summary:          return "summary"
        case .transition:       return "transition"
        case .takeaways:        return "takeaways"
        case .recap:            return "recap"
        case .closing:          return "closing"
        case .unknown(let raw): return raw
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// A single narration segment — one presigned audio asset within a chapter plan.
///
/// Segments are played in array order. `segmentId` is unique only WITHIN one
/// plan (the deployed backend repeats "summary" across a book's chapters), so
/// downloaded bytes are filed by the object path the `url` names, never by this
/// id. The `url` is a short-lived presigned URL that stops working at the plan's
/// ``AudioNarrationPlan/expiresAt``.
public struct AudioSegment: Codable, Sendable, Identifiable, Equatable {
    /// The segment's identity within its plan.
    public let segmentId: String
    /// The segment's role in the chapter narrative (wire key `type`).
    public let kind: AudioSegmentKind
    /// Presigned asset URL. Short-lived — may expire during long listening sessions.
    public let url: URL
    /// Server-provided duration hint (seconds). The deployed route sends it only
    /// for its constant-bitrate segment types; the loaded asset is authoritative.
    public let durationSeconds: Double?
    /// Exact byte length of the object, when the server said so.
    public let contentLength: Int?
    /// Short caption text, when the segment has a known narration script.
    public let text: String?
    /// Whether the object serves byte ranges, when the server said so.
    public let rangeSupported: Bool?

    public var id: String { segmentId }

    private enum CodingKeys: String, CodingKey {
        case segmentId
        case kind = "type"
        case url
        case durationSeconds
        case contentLength
        case text
        case rangeSupported
    }

    public init(
        segmentId: String,
        kind: AudioSegmentKind,
        url: URL,
        durationSeconds: Double? = nil,
        contentLength: Int? = nil,
        text: String? = nil,
        rangeSupported: Bool? = nil
    ) {
        self.segmentId = segmentId
        self.kind = kind
        self.url = url
        self.durationSeconds = durationSeconds
        self.contentLength = contentLength
        self.text = text
        self.rangeSupported = rangeSupported
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The identity a playable segment cannot do without: which slot it is,
        // what role it plays and where its bytes are.
        segmentId = try c.decode(String.self, forKey: .segmentId)
        kind = try c.decode(AudioSegmentKind.self, forKey: .kind)
        url = try c.decode(URL.self, forKey: .url)
        // Additive hints never fail a segment.
        durationSeconds = try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        contentLength = try? c.decodeIfPresent(Int.self, forKey: .contentLength)
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        rangeSupported = try? c.decodeIfPresent(Bool.self, forKey: .rangeSupported)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(segmentId, forKey: .segmentId)
        try c.encode(kind, forKey: .kind)
        try c.encode(url, forKey: .url)
        try c.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
        try c.encodeIfPresent(contentLength, forKey: .contentLength)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(rangeSupported, forKey: .rangeSupported)
    }
}

/// A personalised narration plan for a single chapter — the RAW body of
/// `GET /book/books/{bookId}/chapters/{n}/audio?mode=plan`.
///
/// Segments must be played in array order for a coherent narrative. A body
/// wrapped as `{ "plan": … }` still decodes (fallback), but the deployed route
/// never sends one, and the encoder always writes the raw shape.
public struct AudioNarrationPlan: Codable, Sendable, Equatable {
    /// The owning book identifier.
    public let bookId: String
    /// 1-based chapter number.
    public let chapterNumber: Int
    /// Chapter title for Now Playing. The deployed route does NOT send it, so it
    /// is `nil` for a streamed plan and Now Playing falls back to "Chapter N".
    public let chapterTitle: String?
    /// Book title for Now Playing. Never sent by the deployed route.
    public let bookTitle: String?
    /// Cover emoji for Now Playing artwork. Never sent by the deployed route.
    public let coverEmoji: String?
    /// Cover hex color for Now Playing artwork. Never sent by the deployed route.
    public let coverColor: String?
    /// Ordered segments — play in array order for the complete chapter narrative.
    public let segments: [AudioSegment]
    /// Plan schema version (the deployed route sends `1`).
    public let version: Int?
    /// The narration tone the server rendered (`direct` unless asked otherwise).
    public let tone: String?
    /// The narration depth variant the server rendered (`medium` by default).
    public let variant: String?
    /// The instant every presigned segment URL stops working, when the server
    /// said so and it parsed; `nil` is "not known", never "does not expire".
    public let expiresAt: Date?

    public init(
        bookId: String,
        chapterNumber: Int,
        chapterTitle: String?,
        bookTitle: String?,
        coverEmoji: String?,
        coverColor: String?,
        segments: [AudioSegment],
        version: Int? = nil,
        tone: String? = nil,
        variant: String? = nil,
        expiresAt: Date? = nil
    ) {
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.chapterTitle = chapterTitle
        self.bookTitle = bookTitle
        self.coverEmoji = coverEmoji
        self.coverColor = coverColor
        self.segments = segments
        self.version = version
        self.tone = tone
        self.variant = variant
        self.expiresAt = expiresAt
    }

    private enum CodingKeys: String, CodingKey {
        case plan
        case bookId, chapterNumber, chapterTitle, bookTitle, coverEmoji, coverColor
        case segments, version, tone, variant, expiresAt
    }

    public init(from decoder: any Decoder) throws {
        let outer = try decoder.container(keyedBy: CodingKeys.self)
        // Raw first — that is what the route sends. The envelope is accepted
        // only when the raw shape is absent, so a raw plan that one day carries
        // an unrelated `plan` key is still read as itself.
        let c: KeyedDecodingContainer<CodingKeys>
        if !outer.contains(.segments), outer.contains(.plan) {
            c = try outer.nestedContainer(keyedBy: CodingKeys.self, forKey: .plan)
        } else {
            c = outer
        }
        bookId = try c.decode(String.self, forKey: .bookId)
        chapterNumber = try c.decode(Int.self, forKey: .chapterNumber)
        segments = try c.decode([AudioSegment].self, forKey: .segments)
        // Everything below is additive or never sent: none of it may fail a plan.
        chapterTitle = try? c.decodeIfPresent(String.self, forKey: .chapterTitle)
        bookTitle = try? c.decodeIfPresent(String.self, forKey: .bookTitle)
        coverEmoji = try? c.decodeIfPresent(String.self, forKey: .coverEmoji)
        coverColor = try? c.decodeIfPresent(String.self, forKey: .coverColor)
        version = try? c.decodeIfPresent(Int.self, forKey: .version)
        tone = try? c.decodeIfPresent(String.self, forKey: .tone)
        variant = try? c.decodeIfPresent(String.self, forKey: .variant)
        // Read as a string and parsed here, so the answer does not depend on the
        // date strategy of whichever decoder the transport used.
        expiresAt = (try? c.decodeIfPresent(String.self, forKey: .expiresAt))
            .flatMap { $0 }
            .flatMap(Self.parseInstant)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(version, forKey: .version)
        try c.encode(bookId, forKey: .bookId)
        try c.encode(chapterNumber, forKey: .chapterNumber)
        try c.encodeIfPresent(tone, forKey: .tone)
        try c.encodeIfPresent(variant, forKey: .variant)
        try c.encodeIfPresent(
            expiresAt?.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
            forKey: .expiresAt
        )
        try c.encodeIfPresent(chapterTitle, forKey: .chapterTitle)
        try c.encodeIfPresent(bookTitle, forKey: .bookTitle)
        try c.encodeIfPresent(coverEmoji, forKey: .coverEmoji)
        try c.encodeIfPresent(coverColor, forKey: .coverColor)
        try c.encode(segments, forKey: .segments)
    }

    /// ISO-8601 with or without fractional seconds (`new Date().toISOString()`
    /// always sends milliseconds).
    private static func parseInstant(_ text: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
            return date
        }
        return try? Date.ISO8601FormatStyle().parse(text)
    }
}
