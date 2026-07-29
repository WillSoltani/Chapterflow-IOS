import Models
import CoreKit

/// The data contract for the Library + Home features.
///
/// Concrete implementations: ``LiveLibraryRepository`` (production, network + cache)
/// and ``FakeLibraryRepository`` (in-memory, for tests and previews).
public protocol LibraryRepository: Sendable {
    /// Returns the full book catalog. May serve a cached copy if fresh enough.
    func getCatalog() async throws -> [BookCatalogItem]

    /// Returns per-book reading progress for all books the user has opened.
    func getProgressOverview() async throws -> ProgressOverviewResponse

    /// Returns the IDs of books the user has saved/bookmarked.
    func getSaved() async throws -> [String]

    /// Saves or un-saves a book and returns the updated saved ID list.
    func toggleSaved(bookId: String, saved: Bool) async throws -> [String]

    /// Saves or un-saves a book, carrying a stable client mutation identity so a
    /// transport retry cannot double-apply the write (WP-IDEMPOTENCY-01).
    ///
    /// This is the entry point ``SavedBooksStore`` — the single owner of the
    /// saved set — uses. The default implementation forwards to the plain
    /// `toggleSaved(bookId:saved:)` so in-memory and public/guest facades need
    /// not model idempotency at all.
    func toggleSaved(bookId: String, saved: Bool, mutationKey: String) async throws -> [String]

    /// Returns the full search index (books + chapter titles) for global search.
    ///
    /// Implementations cache this index locally. When offline and no cache is
    /// available, callers should fall back to the catalog (no chapter search).
    func getSearchIndex() async throws -> SearchIndexResponse
}

public extension LibraryRepository {
    func toggleSaved(bookId: String, saved: Bool, mutationKey: String) async throws -> [String] {
        try await toggleSaved(bookId: bookId, saved: saved)
    }
}
