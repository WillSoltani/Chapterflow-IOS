/// The type of a notebook entry.
///
/// Server-evolution contract: unrecognised raw values decode to `.unknown(rawValue)`
/// instead of throwing. Views should hide or show a generic icon for `.unknown` entries.
public enum NotebookEntryType: Sendable, Equatable, Hashable {
    case note
    case reflection
    case bookmark
    case commitment
    case highlight
    /// A Share/Action capture uploaded to the account (W1-BE-NOTEBOOK). The GET
    /// returns captures only with `include=captures`.
    case capture
    /// An entry type the client does not recognise. Render generically; never crash.
    case unknown(String)
}

extension NotebookEntryType: RawRepresentable {
    public var rawValue: String {
        switch self {
        case .note:           return "note"
        case .reflection:     return "reflection"
        case .bookmark:       return "bookmark"
        case .commitment:     return "commitment"
        case .highlight:      return "highlight"
        case .capture:        return "capture"
        case .unknown(let s): return s
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "note":       self = .note
        case "reflection": self = .reflection
        case "bookmark":   self = .bookmark
        case "commitment": self = .commitment
        case "highlight":  self = .highlight
        case "capture":    self = .capture
        default:           self = .unknown(rawValue)
        }
    }
}

extension NotebookEntryType: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = NotebookEntryType(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension NotebookEntryType: CaseIterable {
    public static var allCases: [NotebookEntryType] {
        [.note, .reflection, .bookmark, .commitment, .highlight, .capture]
    }
}

// MARK: - NotebookEntry

/// A single entry in the user's notebook (note, bookmark, highlight, etc.).
///
/// Returned within `GET /book/me/notebook`.
/// Context fields (`bookTitle`, `chapterTitle`, `chapterNumber`, `tags`) are
/// optional — the server may omit them on older API versions; views degrade gracefully.
public struct NotebookEntry: Codable, Sendable, Identifiable {
    public let entryId: String
    public let bookId: String
    public let chapterId: String?
    public let type: NotebookEntryType
    /// The user-written text (notes, reflections, commitments).
    public let content: String?
    /// The quoted passage (highlights, bookmarks). Read from `quote`, else from
    /// the `snippet` the deployed and W1 routes send.
    public let quote: String?
    public let createdAt: String
    public let updatedAt: String
    // MARK: Context fields (optional; server may add these in future or current version)
    public let bookTitle: String?
    public let chapterTitle: String?
    public let chapterNumber: Int?
    /// User-defined tags for filtering/organisation.
    public let tags: [String]?
    /// Whether the server can edit/delete this entry (W1-BE-NOTEBOOK: `true` for
    /// highlights and first-class entries, `false` for derived ones). `nil` means
    /// the server did not say — the deployed `ef6f6a7ee` route never does — and
    /// is UNKNOWN, never read as `true`.
    public let mutable: Bool?

    public var id: String { entryId }

    /// All non-empty trimmed tags, or an empty array when `tags` is nil.
    public var effectiveTags: [String] {
        tags?.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? []
    }

    public init(
        entryId: String,
        bookId: String,
        chapterId: String?,
        type: NotebookEntryType,
        content: String?,
        quote: String?,
        createdAt: String,
        updatedAt: String,
        bookTitle: String? = nil,
        chapterTitle: String? = nil,
        chapterNumber: Int? = nil,
        tags: [String]? = nil,
        mutable: Bool? = nil
    ) {
        self.entryId = entryId
        self.bookId = bookId
        self.chapterId = chapterId
        self.type = type
        self.content = content
        self.quote = quote
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.bookTitle = bookTitle
        self.chapterTitle = chapterTitle
        self.chapterNumber = chapterNumber
        self.tags = tags
        self.mutable = mutable
    }

    // MARK: - Wire-shape tolerance (contract reconciliation)
    // Deployed notebook entries are keyed `id` (e.g. "note:<book>:<n>") with
    // no `updatedAt`; `updatedAt` falls back to `createdAt`. Highlights carry the
    // passage as `snippet`, never `quote`; book-level notes and captures carry a
    // null chapter (and captures a null book).

    private enum WireKeys: String, CodingKey {
        case entryId, id
        case bookId, chapterId, type, content, quote, snippet
        case createdAt, updatedAt
        case bookTitle, chapterTitle, chapterNumber, tags, mutable
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKeys.self)
        entryId = try c.decodeRequiredFirst(String.self, keys: [.entryId, .id])
        // The key is always sent; its value is `null` only for an unanchored
        // capture (`_lib/types.ts:1019-1020` @ f6c776d), which is the confirmed "no
        // book" this model writes as "". A missing or mistyped key is not a
        // capture: it fails the entry (V5-01).
        if try c.decodeNil(forKey: .bookId) {
            bookId = ""
        } else {
            bookId = try c.decode(String.self, forKey: .bookId)
        }
        chapterId = c.decodeFirst(String.self, keys: [.chapterId])
        type = c.decodeFirst(NotebookEntryType.self, keys: [.type]) ?? .unknown("")
        content = c.decodeFirst(String.self, keys: [.content])
        quote = c.decodeFirst(String.self, keys: [.quote, .snippet])
        createdAt = c.decodeFirst(String.self, keys: [.createdAt]) ?? ""
        updatedAt = c.decodeFirst(String.self, keys: [.updatedAt, .createdAt]) ?? ""
        bookTitle = c.decodeFirst(String.self, keys: [.bookTitle])
        chapterTitle = c.decodeFirst(String.self, keys: [.chapterTitle])
        chapterNumber = c.decodeFirst(Int.self, keys: [.chapterNumber])
        tags = c.decodeFirst([String].self, keys: [.tags])
        mutable = c.decodeFirst(Bool.self, keys: [.mutable])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKeys.self)
        try c.encode(entryId, forKey: .entryId)
        try c.encode(bookId, forKey: .bookId)
        try c.encodeIfPresent(chapterId, forKey: .chapterId)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(content, forKey: .content)
        try c.encodeIfPresent(quote, forKey: .quote)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(bookTitle, forKey: .bookTitle)
        try c.encodeIfPresent(chapterTitle, forKey: .chapterTitle)
        try c.encodeIfPresent(chapterNumber, forKey: .chapterNumber)
        try c.encodeIfPresent(tags, forKey: .tags)
        try c.encodeIfPresent(mutable, forKey: .mutable)
    }
}

// MARK: - NotebookResponse

/// One page of `GET /book/me/notebook`.
/// Decodes the `entries` array lossily — one malformed entry is dropped and
/// logged while the rest of the list survives.
///
/// The route pages (`notebook/route.ts`: default 500, max 2000) and answers
/// `{ entries, items, totalCount, nextCursor, hasMore }`. A page ends the read
/// when `hasMore == false`. An envelope with neither `hasMore` nor `nextCursor`
/// is the pre-pagination contract (the whole list in one response); a reader
/// never treats a page that says `hasMore: true` as the complete list.
public struct NotebookResponse: Codable, Sendable {
    public let entries: [NotebookEntry]
    /// How many elements the server sent in `entries`, counting any the lossy
    /// decode dropped: what `totalCount` is compared against.
    public let receivedEntryCount: Int
    /// The full filtered count across every page, when the server sent it.
    public let totalCount: Int?
    /// The cursor for the next page; `nil` on the last page.
    public let nextCursor: String?
    /// Whether another page follows. `nil` = the server did not say.
    public let hasMore: Bool?

    private enum CodingKeys: String, CodingKey { case entries, totalCount, nextCursor, hasMore }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.entries = try container.decodeLossy(NotebookEntry.self, forKey: .entries)
        self.receivedEntryCount = try container.nestedUnkeyedContainer(forKey: .entries).count ?? entries.count
        self.totalCount = try? container.decodeIfPresent(Int.self, forKey: .totalCount)
        self.nextCursor = try? container.decodeIfPresent(String.self, forKey: .nextCursor)
        self.hasMore = try? container.decodeIfPresent(Bool.self, forKey: .hasMore)
    }
}
