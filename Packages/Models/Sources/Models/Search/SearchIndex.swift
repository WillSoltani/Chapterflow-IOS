import Foundation

/// The full search index returned by `GET /book/search-index`.
///
/// Contains books with their chapter titles so the client can search
/// across all content without hitting per-chapter endpoints. Decoded
/// lossily — one malformed book is dropped while the rest survive.
///
/// ## Wire-shape tolerance (contract reconciliation)
/// The deployed route returns a BARE ARRAY of search *documents*
/// (`lib/search-types.ts:2-14`), written by the publish step's
/// `search-index-builder.ts:58-168`: one `type:"book"` document per book, one
/// `type:"chapter"` document per chapter (`chapterNumber`, `chapterTitle`, no
/// `chapterId`), and `type:"takeaway"` / `type:"example"` documents. Decoding
/// groups them by `bookId` into one ``SearchIndexBook`` per book, folds the
/// chapter documents into its ``SearchIndexBook/chapters`` (ordered by number),
/// and ignores every other document type. Caches and fixtures use the canonical
/// `{"books": […]}` envelope. Both decode; encoding stays canonical. See
/// docs/API-CONTRACT-MISMATCH-AND-RECONCILIATION-PLAN.md.
///
/// An index with no books is **unknown**, never "the catalog has no books": the
/// route answers a failed or empty S3 read with the same `200 []` it would send
/// for a genuinely empty index (`search-index/route.ts:42-47`). Callers must not
/// store it over a non-empty cache or commit it as a search verdict.
public struct SearchIndexResponse: Codable, Sendable {
    public let books: [SearchIndexBook]

    private enum CodingKeys: String, CodingKey { case books }

    public init(books: [SearchIndexBook]) {
        self.books = books
    }

    public init(from decoder: any Decoder) throws {
        // Deployed shape: a bare top-level array of search documents.
        if let bare = try? LossyArray<SearchIndexDocument>(from: decoder) {
            self.books = SearchIndexDocument.group(bare.elements)
            return
        }
        // Canonical shape: {"books": […]}.
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.books = try container.decodeLossy(SearchIndexBook.self, forKey: .books)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(books, forKey: .books)
    }
}

/// A book entry in the search index, including its lightweight chapter list.
///
/// Identical to `BookCatalogItem` in shape but carries `chapters` so the
/// client can match chapter titles to queries. Use tolerant decoding per RF2.
public struct SearchIndexBook: Codable, Sendable, Identifiable {
    public let bookId: String
    public let title: String
    public let author: String
    public let categories: [String]
    public let tags: [String]
    public let cover: Cover?
    /// The chapter list the entry carried, or `nil` when it carried none (V5-01).
    /// Only the client's own canonical cache shape carries a list here (the
    /// deployed route sends documents), and a cached entry without one decodes
    /// (cache compatibility), so absent is unknown and stays absent: it is never
    /// re-encoded as a measured `[]`.
    private let reportedChapters: [SearchIndexChapter]?
    /// The chapters to search: the reported list, or none when it is unknown.
    /// Searching nothing claims nothing; no count is drawn from it.
    public var chapters: [SearchIndexChapter] { reportedChapters ?? [] }

    public var id: String { bookId }

    public init(
        bookId: String,
        title: String,
        author: String,
        categories: [String],
        tags: [String],
        cover: Cover?,
        chapters: [SearchIndexChapter]
    ) {
        self.bookId = bookId
        self.title = title
        self.author = author
        self.categories = categories
        self.tags = tags
        self.cover = cover?.identified(as: bookId)
        self.reportedChapters = chapters
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Deployed index entries key the id `bookId` (with a composite `id`
        // like "book:slug" alongside) and the title `bookTitle`.
        bookId = try container.decodeRequiredFirst(String.self, keys: [.bookId, .id])
        title = container.decodeFirst(String.self, keys: [.title, .bookTitle]) ?? ""
        author = container.decodeFirst(String.self, keys: [.author]) ?? ""
        categories = (try? container.decode([String].self, forKey: .categories)) ?? []
        tags = (try? container.decode([String].self, forKey: .tags)) ?? []
        cover = (try? container.decodeIfPresent(Cover.self, forKey: .cover))?.identified(as: bookId)
        // The canonical `{"books": […]}` shape is the client's own (caches,
        // fixtures; the deployed route sends documents). A cached entry without a
        // list still decodes, so a missing or mistyped list is unknown (V5-01).
        reportedChapters = try? container.decodeLossy(SearchIndexChapter.self, forKey: .chapters)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bookId, forKey: .bookId)
        try container.encode(title, forKey: .title)
        try container.encode(author, forKey: .author)
        try container.encode(categories, forKey: .categories)
        try container.encode(tags, forKey: .tags)
        try container.encodeIfPresent(cover, forKey: .cover)
        try container.encodeIfPresent(reportedChapters, forKey: .chapters)
    }

    private enum CodingKeys: String, CodingKey {
        case bookId, id, bookTitle
        case title, author, categories, tags, cover, chapters
    }
}

/// A lightweight chapter entry in the search index (title only, no content).
public struct SearchIndexChapter: Codable, Sendable, Identifiable {
    public let chapterId: String
    public let number: Int
    public let title: String

    public var id: String { chapterId }

    public init(chapterId: String, number: Int, title: String) {
        self.chapterId = chapterId
        self.number = number
        self.title = title
    }
}

// MARK: - Deployed document decoding

/// One element of the deployed bare-array index (`lib/search-types.ts:2-14`).
///
/// Only `book` and `chapter` documents contribute: a `book` document supplies a
/// book row's metadata, a `chapter` document one chapter. `takeaway`, `example`
/// and any type this client does not know decode as ``Kind/other`` and are
/// dropped by ``group(_:)``. An element with no `type` key at all is a legacy
/// per-book entry (the pre-document shape) and is read as a book row.
struct SearchIndexDocument: Decodable {
    enum Kind { case book, chapter, other }

    let kind: Kind
    let bookId: String
    let title: String?
    let author: String?
    let categories: [String]?
    let tags: [String]?
    let cover: Cover?
    /// Chapters this document contributes: a `chapter` document's own entry, or
    /// a legacy per-book entry's inline `chapters` list.
    let chapters: [SearchIndexChapter]

    private enum CodingKeys: String, CodingKey {
        case type, bookId, id, bookTitle, title, author, categories, tags, cover, chapters
        case chapterId, chapterNumber, chapterTitle
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind: Kind
        let typed = c.contains(.type)
        if typed {
            switch c.decodeFirst(String.self, keys: [.type]) {
            case "book": kind = .book
            case "chapter": kind = .chapter
            default: kind = .other
            }
        } else {
            kind = .book
        }
        // A chapter document names its book only by `bookId`: its `id` is the
        // composite "chapter:<book>:<n>", never a book identity.
        bookId = kind == .chapter
            ? try c.decode(String.self, forKey: .bookId)
            : try c.decodeRequiredFirst(String.self, keys: [.bookId, .id])
        title = c.decodeFirst(String.self, keys: [.title, .bookTitle])
        author = c.decodeFirst(String.self, keys: [.author])
        categories = c.decodeFirst([String].self, keys: [.categories])
        tags = c.decodeFirst([String].self, keys: [.tags])
        cover = c.decodeFirst(Cover.self, keys: [.cover])
        switch kind {
        case .chapter:
            // A chapter document with no readable number or title cannot be a
            // chapter row; it contributes nothing rather than a made-up one.
            guard let number = c.decodeFirst(Int.self, keys: [.chapterNumber]),
                  let chapterTitle = c.decodeFirst(String.self, keys: [.chapterTitle]),
                  !chapterTitle.isEmpty else {
                self.kind = .other
                chapters = []
                return
            }
            // The builder never sets `chapterId`, so the synthesized identity
            // carries the book: a per-book id would collide across books.
            let chapterId = c.decodeFirst(String.self, keys: [.chapterId]) ?? "chapter:\(bookId):\(number)"
            chapters = [SearchIndexChapter(chapterId: chapterId, number: number, title: chapterTitle)]
        case .book where typed:
            // A deployed `type:"book"` document never carries chapters
            // (`publish/search-index-builder.ts:60-69` @ f6c776d): its chapters
            // arrive as `type:"chapter"` documents, so it contributes none by contract.
            chapters = []
        case .book:
            // A legacy untyped per-book entry carried its whole list inline: a
            // missing or mistyped list fails the entry, never "no chapters" (V5-01).
            chapters = try c.decodeLossy(SearchIndexChapter.self, forKey: .chapters)
        case .other:
            chapters = []
        }
        self.kind = kind
    }

    /// Groups documents into one book row per distinct `bookId`, in first-seen
    /// order. A `book` document's metadata wins over a `chapter` document's;
    /// chapters are de-duplicated by number and ordered by it.
    static func group(_ documents: [SearchIndexDocument]) -> [SearchIndexBook] {
        var order: [String] = []
        var heads: [String: SearchIndexDocument] = [:]
        var chapters: [String: [Int: SearchIndexChapter]] = [:]
        for document in documents where document.kind != .other {
            let id = document.bookId
            if let head = heads[id] {
                if head.kind == .chapter && document.kind == .book { heads[id] = document }
            } else {
                order.append(id)
                heads[id] = document
            }
            for chapter in document.chapters where chapters[id]?[chapter.number] == nil {
                chapters[id, default: [:]][chapter.number] = chapter
            }
        }
        return order.compactMap { id in
            guard let head = heads[id] else { return nil }
            return SearchIndexBook(
                bookId: id,
                title: head.title ?? "",
                author: head.author ?? "",
                categories: head.categories ?? [],
                tags: head.tags ?? [],
                cover: head.cover,
                chapters: (chapters[id] ?? [:]).values.sorted { $0.number < $1.number }
            )
        }
    }
}
