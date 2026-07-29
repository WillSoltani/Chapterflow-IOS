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
    ///   offline label. That degradation is specified and covered by
    ///   `LibraryProvenanceDefaultTests`, not accidental — but it is a
    ///   degradation, and a wrapper that can front a caching repository should
    ///   override both provenance methods with a plain `try await base.…`.
    func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse>

    /// Returns the catalog together with its provenance. Same contract as
    /// ``loadSearchIndex()``; used by search's degraded catalog fallback.
    func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]>
}

public extension LibraryRepository {
    func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse> {
        LibraryPayload(value: try await getSearchIndex(), origin: .unknown)
    }

    func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        LibraryPayload(value: try await getCatalog(), origin: .unknown)
    }
}
