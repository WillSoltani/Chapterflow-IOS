import Testing
import Foundation
import CoreSpotlight
import DesignSystem
@testable import LibraryFeature
import Models
import CoreKit
import Fixtures

// MARK: - URL helpers

@Suite("SpotlightIndexer URL helpers")
struct SpotlightURLTests {

    @Test("bookURL produces chapterflow://book/{id}")
    func bookURLFormat() {
        let url = SpotlightIndexer.bookURL(bookId: "b-atomic-habits")
        #expect(url == "chapterflow://book/b-atomic-habits")
    }

    @Test("chapterURL produces chapterflow://book/{id}/chapter/{n}")
    func chapterURLFormat() {
        let url = SpotlightIndexer.chapterURL(bookId: "b-deep-work", number: 3)
        #expect(url == "chapterflow://book/b-deep-work/chapter/3")
    }

    @Test("domainIdentifier groups by book")
    func domainIdentifierFormat() {
        let domain = SpotlightIndexer.domainIdentifier(bookId: "b-thinking")
        #expect(domain == "com.chapterflow.book.b-thinking")
    }

    @Test("bookURL is parseable by DeepLink")
    func bookURLParsesAsDeepLink() throws {
        let urlStr = SpotlightIndexer.bookURL(bookId: "b-atomic-habits")
        let url = try #require(URL(string: urlStr))
        let link = try #require(DeepLink(url: url))
        if case .book(let id) = link {
            #expect(id == "b-atomic-habits")
        } else {
            Issue.record("Expected .book deep link, got \(link)")
        }
    }

    @Test("chapterURL is parseable by DeepLink")
    func chapterURLParsesAsDeepLink() throws {
        let urlStr = SpotlightIndexer.chapterURL(bookId: "b-atomic-habits", number: 2)
        let url = try #require(URL(string: urlStr))
        let link = try #require(DeepLink(url: url))
        if case .chapter(let bookId, let number) = link {
            #expect(bookId == "b-atomic-habits")
            #expect(number == 2)
        } else {
            Issue.record("Expected .chapter deep link, got \(link)")
        }
    }
}

// MARK: - Item building

@Suite("SpotlightIndexer.buildItems")
struct SpotlightBuildItemsTests {

    private static let sampleBooks: [BookCatalogItem] = Fixtures.books

    private static func makeSearchBook(
        bookId: String,
        title: String,
        author: String,
        chapterCount: Int
    ) -> SearchIndexBook {
        let chapters = (1...max(1, chapterCount)).map { n in
            SearchIndexChapter(chapterId: "\(bookId)-ch\(n)", number: n, title: "Chapter \(n) Title")
        }
        return SearchIndexBook(
            bookId: bookId,
            title: title,
            author: author,
            categories: ["Test"],
            tags: [],
            cover: nil,
            chapters: chapters
        )
    }

    @Test("no books → no items")
    func emptyBooksProducesNoItems() {
        let items = SpotlightIndexer.buildItems(books: [], searchBooks: [])
        #expect(items.isEmpty)
    }

    @Test("book with no search-index entry produces one item")
    func bookWithNoChaptersProducesOneItem() {
        let books = [Fixtures.atomicHabits]
        let items = SpotlightIndexer.buildItems(books: books, searchBooks: [])
        #expect(items.count == 1)
        #expect(items[0].uniqueIdentifier == SpotlightIndexer.bookURL(bookId: "b-atomic-habits"))
    }

    @Test("book with N chapters produces 1 + N items")
    func bookWithChaptersProducesCorrectCount() {
        let searchBook = Self.makeSearchBook(
            bookId: "b-atomic-habits",
            title: "Atomic Habits",
            author: "James Clear",
            chapterCount: 5
        )
        let items = SpotlightIndexer.buildItems(
            books: [Fixtures.atomicHabits],
            searchBooks: [searchBook]
        )
        #expect(items.count == 6) // 1 book + 5 chapters
    }

    @Test("three books each with 3 chapters produces 3 + 9 = 12 items")
    func multipleBooks() {
        let books = Self.sampleBooks
        let searchBooks = books.map { book in
            Self.makeSearchBook(
                bookId: book.bookId,
                title: book.title,
                author: book.author,
                chapterCount: 3
            )
        }
        let items = SpotlightIndexer.buildItems(books: books, searchBooks: searchBooks)
        #expect(items.count == 12)
    }

    @Test("each book item has the correct uniqueIdentifier")
    func bookItemHasCorrectURL() {
        let books = Self.sampleBooks
        let items = SpotlightIndexer.buildItems(books: books, searchBooks: [])
        let bookURLs = items.map(\.uniqueIdentifier)
        for book in books {
            #expect(bookURLs.contains(SpotlightIndexer.bookURL(bookId: book.bookId)))
        }
    }

    @Test("chapter items use chapterflow://book/{id}/chapter/{n}")
    func chapterItemHasCorrectURL() {
        let searchBook = Self.makeSearchBook(
            bookId: "b-deep-work",
            title: "Deep Work",
            author: "Cal Newport",
            chapterCount: 3
        )
        let items = SpotlightIndexer.buildItems(
            books: [Fixtures.deepWork],
            searchBooks: [searchBook]
        )
        let chapterItems = items.filter { $0.uniqueIdentifier.contains("/chapter/") }
        #expect(chapterItems.count == 3)
        for (idx, item) in chapterItems.enumerated() {
            let expected = SpotlightIndexer.chapterURL(bookId: "b-deep-work", number: idx + 1)
            #expect(item.uniqueIdentifier == expected)
        }
    }

    @Test("all items for a book share the same domainIdentifier")
    func itemsShareDomainIdentifier() {
        let searchBook = Self.makeSearchBook(
            bookId: "b-atomic-habits",
            title: "Atomic Habits",
            author: "James Clear",
            chapterCount: 3
        )
        let items = SpotlightIndexer.buildItems(
            books: [Fixtures.atomicHabits],
            searchBooks: [searchBook]
        )
        let expected = SpotlightIndexer.domainIdentifier(bookId: "b-atomic-habits")
        for item in items {
            #expect(item.domainIdentifier == expected)
        }
    }

    @Test("book item title matches book title")
    func bookItemTitle() {
        let items = SpotlightIndexer.buildItems(
            books: [Fixtures.atomicHabits],
            searchBooks: []
        )
        #expect(items[0].attributeSet.title == "Atomic Habits")
    }

    @Test("chapter item title matches chapter title from search index")
    func chapterItemTitle() {
        let searchBook = Self.makeSearchBook(
            bookId: "b-atomic-habits",
            title: "Atomic Habits",
            author: "James Clear",
            chapterCount: 1
        )
        let items = SpotlightIndexer.buildItems(
            books: [Fixtures.atomicHabits],
            searchBooks: [searchBook]
        )
        let chapterItem = items.first { $0.uniqueIdentifier.contains("/chapter/") }
        #expect(chapterItem?.attributeSet.title == "Chapter 1 Title")
    }

    @Test("items do not expire (expirationDate is distantFuture)")
    func itemsDoNotExpire() {
        let items = SpotlightIndexer.buildItems(books: [Fixtures.atomicHabits], searchBooks: [])
        #expect(items[0].expirationDate == .distantFuture)
    }

    @Test("search-index entries for other books do not bleed into unrelated books")
    func isolationBetweenBooks() {
        let deepWorkSearchBook = Self.makeSearchBook(
            bookId: "b-deep-work",
            title: "Deep Work",
            author: "Cal Newport",
            chapterCount: 4
        )
        // Only Atomic Habits in the catalog
        let items = SpotlightIndexer.buildItems(
            books: [Fixtures.atomicHabits],
            searchBooks: [deepWorkSearchBook]
        )
        // Deep Work chapters should NOT appear — no catalog entry for them
        #expect(items.count == 1)
        #expect(items[0].uniqueIdentifier == SpotlightIndexer.bookURL(bookId: "b-atomic-habits"))
    }
}

// MARK: - Test seams (SPOTLIGHT)

/// Records renders. `renderThumbnail` itself is UIKit-only and not compiled by the
/// macOS test host, so what it is asked to draw goes through the injected renderer.
private final class ThumbnailRenderCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var colors: [String?] = []
    var count: Int { lock.withLock { colors.count } }
    /// The colour of each render, in order.
    var hexColors: [String?] { lock.withLock { colors } }

    var renderer: SpotlightThumbnailRenderer {
        { [self] emoji, hexColor in
            lock.withLock { colors.append(hexColor) }
            return Data((emoji ?? "none").utf8)
        }
    }
}

/// Records every Core Spotlight write the indexer makes.
private final class RecordingSpotlightClient: SpotlightIndexClient, @unchecked Sendable {
    private let lock = NSLock()
    private var indexed: [String] = []
    private var domains: [String] = []
    private var identifiers: [String] = []

    var indexedIdentifiers: [String] { lock.withLock { indexed } }
    var deletedDomains: [String] { lock.withLock { domains } }
    var deletedIdentifiers: [String] { lock.withLock { identifiers } }
    var deleteCount: Int { lock.withLock { domains.count + identifiers.count } }

    func indexItems(_ items: [CSSearchableItem]) async {
        let ids = items.map(\.uniqueIdentifier)
        lock.withLock { indexed += ids }
    }

    func deleteItems(domainIdentifiers: [String]) async {
        lock.withLock { domains += domainIdentifiers }
    }

    func deleteItems(identifiers ids: [String]) async {
        lock.withLock { identifiers += ids }
    }
}

/// The ledger as the device keeps it across launches: shared by indexer instances.
private final class InMemorySpotlightLedger: SpotlightIndexLedger, @unchecked Sendable {
    private let lock = NSLock()
    private var record: [String: [Int]] = [:]

    func load() -> [String: [Int]] { lock.withLock { record } }
    func save(_ indexed: [String: [Int]]) { lock.withLock { record = indexed } }
}

private func searchBook(_ book: BookCatalogItem, chapters: ClosedRange<Int>) -> SearchIndexBook {
    SearchIndexBook(
        bookId: book.bookId, title: book.title, author: book.author,
        categories: book.categories, tags: book.tags, cover: book.cover,
        chapters: chapters.map { SearchIndexChapter(chapterId: "\(book.bookId)-\($0)", number: $0, title: "Chapter \($0)") }
    )
}

// MARK: - One thumbnail per book (SPOTLIGHT, target Q)

@Suite("SpotlightIndexer — one thumbnail per book")
struct SpotlightThumbnailReuseTests {

    @Test("a book with 12 chapters renders exactly one thumbnail, shared by its 13 items")
    func oneRenderPerBook() throws {
        let counter = ThumbnailRenderCounter()
        let items = SpotlightIndexer.buildItems(
            books: [Fixtures.atomicHabits],
            searchBooks: [searchBook(Fixtures.atomicHabits, chapters: 1...12)],
            renderThumbnail: counter.renderer
        )

        #expect(items.count == 13)
        #expect(counter.count == 1, "rendered \(counter.count) thumbnails for one book")
        let thumbnails = Set(items.compactMap(\.attributeSet.thumbnailData))
        #expect(thumbnails.count == 1)
        #expect(items.allSatisfy { $0.attributeSet.thumbnailData != nil }, "a chapter item lost its book's thumbnail")
    }

    @Test("an indexing pass renders one thumbnail per book, whatever the chapter count")
    func onePassOneRenderPerBook() async {
        let counter = ThumbnailRenderCounter()
        let indexer = SpotlightIndexer(
            renderThumbnail: counter.renderer,
            client: RecordingSpotlightClient(),
            ledger: InMemorySpotlightLedger()
        )
        let books = Fixtures.books
        await indexer.index(books: books, searchBooks: books.map { searchBook($0, chapters: 1...9) })

        #expect(counter.count == books.count)
    }

    @Test("a thumbnail is drawn in the server's colour, else in the book's own colour")
    func thumbnailColour() {
        let counter = ThumbnailRenderCounter()
        let books = [("deep-work", nil), ("grit", "#1B4332"), ("mindset", "not a colour")].map { id, color in
            BookCatalogItem(
                bookId: id, title: id, author: "", categories: [], tags: [],
                cover: Cover(emoji: "🎯", color: color), variantFamily: .emh
            )
        }
        _ = SpotlightIndexer.buildItems(books: books, searchBooks: [], renderThumbnail: counter.renderer)

        #expect(counter.hexColors == [
            CFCoverPalette.tint(forBook: "deep-work").hex,
            "#1B4332",
            CFCoverPalette.tint(forBook: "mindset").hex
        ])
    }
}

// MARK: - Deployed document index (SPOTLIGHT consumer of SEARCH-SHAPE, target H)

@Suite("SpotlightIndexer — the deployed document index")
struct SpotlightDeployedIndexTests {

    @Test("the document index yields one item per chapter under its book's domain")
    func chapterItemsFromDocuments() throws {
        let index = try DeployedSearchIndex.decodedDocuments()
        let books = [Fixtures.atomicHabits, Fixtures.deepWork]

        let items = SpotlightIndexer.buildItems(books: books, searchBooks: index.books)

        let chapterItems = items.filter { $0.uniqueIdentifier.contains("/chapter/") }
        #expect(chapterItems.map(\.uniqueIdentifier) == [
            SpotlightIndexer.chapterURL(bookId: "b-atomic-habits", number: 1),
            SpotlightIndexer.chapterURL(bookId: "b-atomic-habits", number: 2),
            SpotlightIndexer.chapterURL(bookId: "b-deep-work", number: 1),
            SpotlightIndexer.chapterURL(bookId: "b-deep-work", number: 2),
        ])
        for item in chapterItems {
            let bookId = item.uniqueIdentifier.contains("b-deep-work") ? "b-deep-work" : "b-atomic-habits"
            #expect(item.domainIdentifier == SpotlightIndexer.domainIdentifier(bookId: bookId))
        }
        #expect(items.count == 6, "one item per book plus one per chapter document")
    }
}

// MARK: - Withdrawn books are deleted (SPOTLIGHT, target R)

@Suite("SpotlightIndexer — withdrawn books leave Spotlight")
struct SpotlightWithdrawalTests {

    private static let atomic = Fixtures.atomicHabits
    private static let deep = Fixtures.deepWork

    @Test("a pass without book X deletes X's domain, including from a fresh indexer instance")
    func withdrawnBookDeletedAcrossLaunches() async {
        let ledger = InMemorySpotlightLedger()
        let firstLaunch = RecordingSpotlightClient()
        await SpotlightIndexer(renderThumbnail: { _, _ in nil }, client: firstLaunch, ledger: ledger)
            .index(books: [Self.atomic, Self.deep],
                   searchBooks: [searchBook(Self.atomic, chapters: 1...3), searchBook(Self.deep, chapters: 1...2)])
        #expect(firstLaunch.deleteCount == 0)

        // A later launch: a new indexer, the same device ledger. Deep Work left the catalog.
        let nextLaunch = RecordingSpotlightClient()
        await SpotlightIndexer(renderThumbnail: { _, _ in nil }, client: nextLaunch, ledger: ledger)
            .index(books: [Self.atomic], searchBooks: [searchBook(Self.atomic, chapters: 1...3)])

        #expect(nextLaunch.deletedDomains == [SpotlightIndexer.domainIdentifier(bookId: Self.deep.bookId)])
        #expect(nextLaunch.deletedIdentifiers.isEmpty)
        #expect(!nextLaunch.indexedIdentifiers.contains { $0.contains(Self.deep.bookId) })
        #expect(ledger.load() == [Self.atomic.bookId: [1, 2, 3]])
    }

    @Test("chapter items a book no longer has are deleted; its current chapters stay")
    func staleChaptersDeleted() async {
        let ledger = InMemorySpotlightLedger()
        let client = RecordingSpotlightClient()
        let indexer = SpotlightIndexer(renderThumbnail: { _, _ in nil }, client: client, ledger: ledger)
        await indexer.index(books: [Self.atomic], searchBooks: [searchBook(Self.atomic, chapters: 1...4)])

        await indexer.index(books: [Self.atomic], searchBooks: [searchBook(Self.atomic, chapters: 1...2)])

        #expect(client.deletedIdentifiers == [
            SpotlightIndexer.chapterURL(bookId: Self.atomic.bookId, number: 3),
            SpotlightIndexer.chapterURL(bookId: Self.atomic.bookId, number: 4),
        ])
        #expect(client.deletedDomains.isEmpty)
        #expect(ledger.load() == [Self.atomic.bookId: [1, 2]])
    }

    @Test("a pass with an unknown catalog or an unknown chapter index deletes nothing")
    func unknownPassDeletesNothing() async {
        let ledger = InMemorySpotlightLedger()
        let client = RecordingSpotlightClient()
        let indexer = SpotlightIndexer(renderThumbnail: { _, _ in nil }, client: client, ledger: ledger)
        await indexer.index(books: [Self.atomic, Self.deep],
                            searchBooks: [searchBook(Self.atomic, chapters: 1...3), searchBook(Self.deep, chapters: 1...2)])
        let known = ledger.load()

        // Unknown catalog (empty): nothing indexed, nothing deleted.
        await indexer.index(books: [], searchBooks: [searchBook(Self.atomic, chapters: 1...3)])
        // Unknown chapter index (the route's `200 []`): Deep Work is missing from
        // the catalog this time, and Atomic Habits must not become "0 chapters".
        await indexer.index(books: [Self.atomic], searchBooks: [])

        #expect(client.deleteCount == 0, "an unknown pass deleted \(client.deletedDomains + client.deletedIdentifiers)")
        #expect(ledger.load() == known, "an unknown pass rewrote what the device has indexed")
    }

    @Test("a book the index lists with no chapters keeps its chapter items")
    func chapterlessIndexEntryIsUnknown() async {
        let ledger = InMemorySpotlightLedger()
        let client = RecordingSpotlightClient()
        let indexer = SpotlightIndexer(renderThumbnail: { _, _ in nil }, client: client, ledger: ledger)
        await indexer.index(books: [Self.atomic, Self.deep],
                            searchBooks: [searchBook(Self.atomic, chapters: 1...3), searchBook(Self.deep, chapters: 1...2)])

        // The committed prod capture holds only `book` documents: a known index
        // whose entry for a book carries no chapter list.
        let bookOnly = SearchIndexBook(bookId: Self.atomic.bookId, title: Self.atomic.title, author: Self.atomic.author,
                                       categories: [], tags: [], cover: nil, chapters: [])
        await indexer.index(books: [Self.atomic, Self.deep],
                            searchBooks: [bookOnly, searchBook(Self.deep, chapters: 1...2)])

        #expect(client.deleteCount == 0)
        #expect(ledger.load()[Self.atomic.bookId] == [1, 2, 3])
    }
}
