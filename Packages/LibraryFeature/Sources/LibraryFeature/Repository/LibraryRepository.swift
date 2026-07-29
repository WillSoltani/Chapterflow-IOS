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

    /// Saves or un-saves a book under a client mutation identity.
    ///
    /// - Parameter mutationKey: stable identity for this user action
    ///   (WP-IDEMPOTENCY-01) so a transport retry cannot double-apply it. The same
    ///   toggle must be equally idempotent from every screen that offers it.
    func toggleSaved(bookId: String, saved: Bool, mutationKey: String) async throws -> [String]

    /// Returns the full search index (books + chapter titles) for global search.
    ///
    /// Implementations cache this index locally. When offline and no cache is
    /// available, callers should fall back to the catalog (no chapter search).
    func getSearchIndex() async throws -> SearchIndexResponse
}

public extension LibraryRepository {
    /// Default for facades that carry no mutation identity (e.g. the guest
    /// catalog, which cannot save at all). Production implementations override
    /// this and send the key.
    func toggleSaved(bookId: String, saved: Bool, mutationKey: String) async throws -> [String] {
        try await toggleSaved(bookId: bookId, saved: saved)
    }
}
