import CoreSpotlight
import DesignSystem
import Foundation
import Models
import CoreKit

#if canImport(UIKit)
import UIKit
#endif

/// Renders a book's cover (emoji + hex colour) as Spotlight thumbnail data.
public typealias SpotlightThumbnailRenderer = @Sendable (_ emoji: String?, _ hexColor: String?) -> Data?

/// The Core Spotlight writes ``SpotlightIndexer`` makes, behind a seam so a host
/// test can record them. Production uses ``CoreSpotlightIndexClient``.
public protocol SpotlightIndexClient: Sendable {
    func indexItems(_ items: [CSSearchableItem]) async
    func deleteItems(domainIdentifiers: [String]) async
    func deleteItems(identifiers: [String]) async
}

/// What this device has put into Spotlight: book id → the chapter numbers indexed
/// under it. Core Spotlight cannot be enumerated, so this record, kept across
/// launches, is how a later pass knows which items a withdrawn book left behind.
public protocol SpotlightIndexLedger: Sendable {
    func load() -> [String: [Int]]
    func save(_ indexed: [String: [Int]])
}

/// Indexes books and chapters into Core Spotlight so they surface in system search.
///
/// Design:
/// - `uniqueIdentifier` for each `CSSearchableItem` is a `chapterflow://` deep-link
///   URL, so tapping the Spotlight result routes through `DeepLink(url:)`.
/// - `domainIdentifier` groups chapters under their book for bulk delete.
/// - All operations run off the main thread (actor isolation).
/// - Indexing is idempotent: re-submitting an existing identifier updates the item.
/// - One thumbnail is rendered per book per pass; its chapter items reuse it.
/// - A pass over a known catalog deletes the items of books that left it, and the
///   chapter items a book no longer has, including items a previous launch
///   indexed (the ``SpotlightIndexLedger`` remembers them).
/// - A pass that does not know the catalog or the chapter index deletes nothing.
///   An empty catalog or an empty chapter index is unknown, never "no books" /
///   "no chapters": the search-index route answers a failed read with `200 []`.
/// - `removeAll()` clears the index on sign-out to honour auth state.
public actor SpotlightIndexer {

    private static let log = AppLog(category: "spotlight")

    private let renderThumbnail: SpotlightThumbnailRenderer
    private let client: any SpotlightIndexClient
    private let ledger: any SpotlightIndexLedger

    public init(
        renderThumbnail: @escaping SpotlightThumbnailRenderer = SpotlightIndexer.defaultThumbnailRenderer,
        client: any SpotlightIndexClient = CoreSpotlightIndexClient(),
        ledger: any SpotlightIndexLedger = UserDefaultsSpotlightIndexLedger()
    ) {
        self.renderThumbnail = renderThumbnail
        self.client = client
        self.ledger = ledger
    }

    // MARK: - Public API

    /// Indexes books and their chapters into Spotlight, then deletes what the
    /// catalog no longer holds.
    ///
    /// - Parameters:
    ///   - books: The full catalog; each book produces one searchable item. Empty
    ///     means unknown: nothing is indexed or deleted.
    ///   - searchBooks: Chapter-level index; each chapter produces one searchable item
    ///     grouped under its parent book's `domainIdentifier`. Empty means unknown:
    ///     book items are still indexed, but nothing is deleted.
    public func index(books: [BookCatalogItem], searchBooks: [SearchIndexBook]) async {
        guard !books.isEmpty else { return }
        let items = Self.buildItems(books: books, searchBooks: searchBooks, renderThumbnail: renderThumbnail)
        let plan = Self.reconcile(previous: ledger.load(), books: books, searchBooks: searchBooks)
        await client.indexItems(items)
        if !plan.withdrawnDomains.isEmpty {
            await client.deleteItems(domainIdentifiers: plan.withdrawnDomains)
        }
        if !plan.staleChapterIdentifiers.isEmpty {
            await client.deleteItems(identifiers: plan.staleChapterIdentifiers)
        }
        ledger.save(plan.indexed)
    }

    /// Removes all ChapterFlow Spotlight items. Call on sign-out.
    public func removeAll() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            CSSearchableIndex.default().deleteAllSearchableItems { error in
                if let error {
                    Self.log.error("Spotlight removeAll failed: \(error.localizedDescription)")
                }
                cont.resume()
            }
        }
    }

    // MARK: - Reconciliation (internal for testing)

    struct Reconciliation: Equatable {
        /// Domains of books the ledger holds that the catalog no longer does.
        var withdrawnDomains: [String]
        /// Chapter items of catalog books whose current chapter list omits them.
        var staleChapterIdentifiers: [String]
        /// The ledger after this pass.
        var indexed: [String: [Int]]
    }

    /// Decides what a pass deletes and what the ledger records afterwards.
    ///
    /// A book's chapters are known only when the index lists some for it; a book
    /// absent from the index, or listed with none, keeps what it had. With no
    /// chapter index at all (empty = unknown) nothing is deleted and the ledger
    /// only grows.
    static func reconcile(
        previous: [String: [Int]],
        books: [BookCatalogItem],
        searchBooks: [SearchIndexBook]
    ) -> Reconciliation {
        let canDelete = !books.isEmpty && !searchBooks.isEmpty
        let chaptersByBook = Dictionary(
            searchBooks.map { ($0.bookId, $0.chapters.map(\.number)) },
            uniquingKeysWith: { first, _ in first }
        )
        var indexed: [String: [Int]] = canDelete ? [:] : previous
        var stale: [String] = []
        for book in books {
            let before = previous[book.bookId] ?? []
            guard let current = chaptersByBook[book.bookId], !current.isEmpty else {
                indexed[book.bookId] = before
                continue
            }
            indexed[book.bookId] = current.sorted()
            if canDelete {
                let kept = Set(current)
                stale += before.filter { !kept.contains($0) }.sorted()
                    .map { chapterURL(bookId: book.bookId, number: $0) }
            }
        }
        let catalogIds = Set(books.map(\.bookId))
        let withdrawn = canDelete
            ? previous.keys.filter { !catalogIds.contains($0) }.sorted().map { domainIdentifier(bookId: $0) }
            : []
        return Reconciliation(withdrawnDomains: withdrawn, staleChapterIdentifiers: stale, indexed: indexed)
    }

    // MARK: - Item construction (internal for testing)

    /// Builds `CSSearchableItem`s for the given books and their chapters.
    ///
    /// This is a static (nonisolated) function so unit tests can verify item
    /// shape without spinning up a real `CSSearchableIndex`.
    static func buildItems(
        books: [BookCatalogItem],
        searchBooks: [SearchIndexBook],
        renderThumbnail: SpotlightThumbnailRenderer = SpotlightIndexer.defaultThumbnailRenderer
    ) -> [CSSearchableItem] {
        var items: [CSSearchableItem] = []
        let searchBooksById = Dictionary(
            searchBooks.map { ($0.bookId, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for book in books {
            let domain = domainIdentifier(bookId: book.bookId)
            // One render per book, shared by the book item and every chapter item.
            let thumbnail = renderThumbnail(
                book.cover?.emoji,
                CFCoverPalette.hex(serverHex: book.cover?.color, bookId: book.bookId)
            )

            // One item per book
            let bookItem = CSSearchableItem(
                uniqueIdentifier: bookURL(bookId: book.bookId),
                domainIdentifier: domain,
                attributeSet: makeBookAttributes(book: book, thumbnail: thumbnail)
            )
            bookItem.expirationDate = .distantFuture
            items.append(bookItem)

            // One item per chapter when a search-index entry exists for this book
            if let searchBook = searchBooksById[book.bookId] {
                for chapter in searchBook.chapters {
                    let chapterItem = CSSearchableItem(
                        uniqueIdentifier: chapterURL(bookId: book.bookId, number: chapter.number),
                        domainIdentifier: domain,
                        attributeSet: makeChapterAttributes(chapter: chapter, book: book, thumbnail: thumbnail)
                    )
                    chapterItem.expirationDate = .distantFuture
                    items.append(chapterItem)
                }
            }
        }
        return items
    }

    // MARK: - URL helpers (internal for testing)

    static func bookURL(bookId: String) -> String {
        "chapterflow://book/\(bookId)"
    }

    static func chapterURL(bookId: String, number: Int) -> String {
        "chapterflow://book/\(bookId)/chapter/\(number)"
    }

    static func domainIdentifier(bookId: String) -> String {
        "com.chapterflow.book.\(bookId)"
    }

    // MARK: - Attribute builders

    private static func makeBookAttributes(book: BookCatalogItem, thumbnail: Data?) -> CSSearchableItemAttributeSet {
        let attrs = CSSearchableItemAttributeSet(contentType: .item)
        attrs.title = book.title
        attrs.contentDescription = "by \(book.author)"
        attrs.keywords = book.categories + book.tags + [book.author]
        attrs.thumbnailData = thumbnail
        return attrs
    }

    private static func makeChapterAttributes(
        chapter: SearchIndexChapter,
        book: BookCatalogItem,
        thumbnail: Data?
    ) -> CSSearchableItemAttributeSet {
        let attrs = CSSearchableItemAttributeSet(contentType: .item)
        attrs.title = chapter.title
        attrs.contentDescription = "\(book.title) · Chapter \(chapter.number) · by \(book.author)"
        attrs.keywords = [book.title, book.author] + book.categories
        attrs.thumbnailData = thumbnail
        return attrs
    }

    // MARK: - Thumbnail rendering

    /// Production renderer: the cover emoji on its colour, as PNG. Hosts without
    /// UIKit (the macOS `swift test` host) render nothing.
    public static let defaultThumbnailRenderer: SpotlightThumbnailRenderer = { emoji, hexColor in
        #if canImport(UIKit)
        renderThumbnail(emoji: emoji, hexColor: hexColor)
        #else
        nil
        #endif
    }

    #if canImport(UIKit)
    /// Renders the book's emoji + color as a PNG thumbnail for Spotlight.
    ///
    /// `UIGraphicsImageRenderer` is thread-safe since iOS 10, so it's safe to
    /// call from a background actor without dispatching to the main thread.
    private static func renderThumbnail(emoji: String?, hexColor: String?) -> Data? {
        let size = CGSize(width: 120, height: 120)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { _ in
            let color = UIColor(hex: hexColor) ?? .systemGray5
            color.setFill()
            UIBezierPath(
                roundedRect: CGRect(origin: .zero, size: size),
                cornerRadius: 16
            ).fill()

            let em = emoji ?? "📖"
            let font = UIFont.systemFont(ofSize: 60)
            let strAttrs: [NSAttributedString.Key: Any] = [.font: font]
            let str = NSAttributedString(string: em, attributes: strAttrs)
            let strSize = str.size()
            str.draw(at: CGPoint(
                x: (size.width - strSize.width) / 2,
                y: (size.height - strSize.height) / 2
            ))
        }
        return image.pngData()
    }
    #endif
}

// MARK: - Production seams

/// ``SpotlightIndexClient`` over `CSSearchableIndex.default()`.
public struct CoreSpotlightIndexClient: SpotlightIndexClient {
    private static let log = AppLog(category: "spotlight")

    public init() {}

    public func indexItems(_ items: [CSSearchableItem]) async {
        guard !items.isEmpty else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            CSSearchableIndex.default().indexSearchableItems(items) { error in
                if let error {
                    Self.log.error("Spotlight index failed: \(error.localizedDescription)")
                }
                cont.resume()
            }
        }
    }

    public func deleteItems(domainIdentifiers: [String]) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: domainIdentifiers) { error in
                if let error {
                    Self.log.error("Spotlight domain delete failed: \(error.localizedDescription)")
                }
                cont.resume()
            }
        }
    }

    public func deleteItems(identifiers: [String]) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers) { error in
                if let error {
                    Self.log.error("Spotlight item delete failed: \(error.localizedDescription)")
                }
                cont.resume()
            }
        }
    }
}

/// ``SpotlightIndexLedger`` in the standard user defaults, so it outlives a launch.
public struct UserDefaultsSpotlightIndexLedger: SpotlightIndexLedger {
    private static let key = "spotlight.indexedChapters.v1"

    public init() {}

    public func load() -> [String: [Int]] {
        (UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [Int]]) ?? [:]
    }

    public func save(_ indexed: [String: [Int]]) {
        UserDefaults.standard.set(indexed, forKey: Self.key)
    }
}

// MARK: - UIColor + hex

#if canImport(UIKit)
private extension UIColor {
    convenience init?(hex: String?) {
        guard let hex else { return nil }
        var str = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if str.hasPrefix("#") { str = String(str.dropFirst()) }
        guard str.count == 6, let value = UInt64(str, radix: 16) else { return nil }
        self.init(
            red:   CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >>  8) & 0xFF) / 255,
            blue:  CGFloat((value      ) & 0xFF) / 255,
            alpha: 1
        )
    }
}
#endif
