import Models
import CoreKit

/// Where a repository answer actually came from.
///
/// A cache-first repository answers most reads without contacting the network,
/// so "the call succeeded" says nothing about how current the data is. Callers
/// that render the data need the difference: AGENTS §13 requires that cached
/// data is never represented as freshly synchronized.
public enum LibraryDataOrigin: Sendable, Equatable {
    /// Fetched from the backend during this call.
    case network
    /// Served from the local cache while a usable network path existed, so a
    /// revalidation either was unnecessary or is running in the background.
    case cache
    /// Served from the local cache while the device had **no** usable network
    /// path. Nothing could be revalidated, and the caller must label the data
    /// as cached rather than current.
    case offlineCache
    /// The conformer does not track provenance (the protocol default). Callers
    /// must treat this as "cannot claim the data is stale *or* fresh" and fall
    /// back to their non-provenance behaviour.
    case unknown
}

/// A repository answer paired with where it came from.
public struct LibraryPayload<Value: Sendable>: Sendable {
    public let value: Value
    public let origin: LibraryDataOrigin

    public init(value: Value, origin: LibraryDataOrigin) {
        self.value = value
        self.origin = origin
    }
}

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

    /// Returns the search index **together with its provenance**.
    ///
    /// Global search uses this instead of ``getSearchIndex()`` because a
    /// cache-first repository answers an offline read successfully: without
    /// provenance the caller cannot tell "just refreshed" from "months-old
    /// disk copy, no network", and would present the latter as current.
    ///
    /// The default implementation delegates to ``getSearchIndex()`` and reports
    /// ``LibraryDataOrigin/unknown``; a conformer that owns a cache must
    /// override it (see ``LiveLibraryRepository``).
    ///
    /// - Important: **A forwarding wrapper must forward this too.** A decorator
    ///   that only re-implements ``getSearchIndex()`` (a guest/public facade, a
    ///   logging or throttling wrapper) silently takes the default and erases
    ///   the provenance of the repository it wraps, so its callers lose the
    ///   offline label. `LibraryProvenanceDefaultTests` pins what that costs;
    ///   every wrapper in the app that can front a caching repository —
    ///   `GuestPublicLibraryRepository` included — overrides both provenance
    ///   methods with a plain `try await base.…`.
    func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse>

    /// Returns the catalog together with its provenance. Same contract as
    /// ``loadSearchIndex()``; used by search's degraded catalog fallback.
    func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]>

    /// The reader's explicit refresh of the catalog (pull-to-refresh).
    ///
    /// Online, the answer must come from the origin during this call
    /// (``LibraryDataOrigin/network``): neither a local cache nor the HTTP
    /// cache may satisfy it, and a failure throws so the caller keeps what it
    /// already shows. Offline, nothing can reach the origin, so it answers what
    /// ``loadCatalog()`` would, provenance included.
    ///
    /// The default delegates to ``loadCatalog()``, which is exact for a
    /// conformer with no cache. A forwarding wrapper must forward this too
    /// (the rule above), or every refresh behind it becomes a cache-first read.
    func refreshCatalog() async throws -> LibraryPayload<[BookCatalogItem]>
}

public extension LibraryRepository {
    func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse> {
        LibraryPayload(value: try await getSearchIndex(), origin: .unknown)
    }

    func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        LibraryPayload(value: try await getCatalog(), origin: .unknown)
    }

    func refreshCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        try await loadCatalog()
    }
}

public extension LibraryRepository {
    func toggleSaved(bookId: String, saved: Bool, mutationKey: String) async throws -> [String] {
        try await toggleSaved(bookId: bookId, saved: saved)
    }
}
