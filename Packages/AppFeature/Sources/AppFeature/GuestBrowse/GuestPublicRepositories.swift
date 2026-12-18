import CoreKit
import LibraryFeature
import Models

/// Public-only guest facade. It never constructs or reaches an account graph.
///
/// The private lanes answer empty rather than throwing, and that is NOT the
/// fabricate-empty-when-offline shape `LiveLibraryRepository` must avoid: for a
/// guest there is no account, so "no progress" and "no saved books" are the
/// permanent, knowable truth of this composition, not an unreachable server.
/// Nothing cached can be erased by it — a guest never confirmed a private set.
struct GuestPublicLibraryRepository: LibraryRepository {
    let base: any LibraryRepository

    func getCatalog() async throws -> [BookCatalogItem] {
        try await base.getCatalog()
    }

    func getProgressOverview() async throws -> ProgressOverviewResponse {
        ProgressOverviewResponse(progress: [])
    }

    func getSaved() async throws -> [String] { [] }

    func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
        _ = (bookId, saved)
        throw AppError.unauthenticated
    }

    func getSearchIndex() async throws -> SearchIndexResponse {
        try await base.getSearchIndex()
    }

    // MARK: - Provenance

    // A facade that forwards only the plain reads inherits the protocol's
    // `.unknown` default and silently erases the provenance of the caching
    // repository underneath it. The data is still an unrevalidated offline
    // cache — the wrapper just stops saying so, and a signed-out user on a
    // plane is shown months-old results as if they were current (AGENTS §13).
    // Public data is public whether or not there is an account, so these
    // forward verbatim.

    func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse> {
        try await base.loadSearchIndex()
    }

    func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        try await base.loadCatalog()
    }

    // A guest's pull-to-refresh must reach the origin exactly as a member's
    // does; the protocol default would make it a cache-first read.
    func refreshCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        try await base.refreshCatalog()
    }
}

/// Public book metadata remains available to guests; every private operation
/// fails closed at the repository boundary.
struct GuestPublicBookDetailRepository: BookDetailRepository {
    let base: any BookDetailRepository

    func getBook(id: String) async throws -> BookManifest {
        try await base.getBook(id: id)
    }

    func getBookState(id: String) async throws -> BookStateGetResponse {
        _ = id
        throw AppError.unauthenticated
    }

    func startBook(id: String) async throws -> StartBookResponse {
        _ = id
        throw AppError.unauthenticated
    }

    func getEntitlements() async throws -> EntitlementResponse {
        throw AppError.unauthenticated
    }
}
