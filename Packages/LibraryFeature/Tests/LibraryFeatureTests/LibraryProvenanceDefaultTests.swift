import Testing
import Foundation
import Models
import CoreKit
import Persistence
@testable import LibraryFeature

/// What a repository that does **not** report provenance costs the caller
/// (WP-SEARCH-01).
///
/// ``LibraryRepository`` ships `loadSearchIndex()` / `loadCatalog()` with a
/// default that answers ``LibraryDataOrigin/unknown``. That default is load
/// bearing in a specific, easy-to-miss way: a *forwarding wrapper* — a guest or
/// public-only facade, a logging decorator — that re-implements only
/// `getSearchIndex()` inherits the default and erases the provenance of the
/// caching repository it wraps. The wrapped answer is still an unrevalidated
/// offline cache; the wrapper just stops saying so.
///
/// These tests pin both halves of that so it is a specified degradation rather
/// than a silent one: the wrapper reports `.unknown`, and the model responds to
/// `.unknown` by *withholding* the offline claim rather than guessing at it.
@Suite("Library repository — provenance default")
struct LibraryProvenanceDefaultTests {

    /// A decorator written the obvious way: forward the two original
    /// requirements, say nothing about the two new ones.
    private struct ForwardingOnlyRepository: LibraryRepository {
        let base: any LibraryRepository

        func getCatalog() async throws -> [BookCatalogItem] { try await base.getCatalog() }
        func getSearchIndex() async throws -> SearchIndexResponse { try await base.getSearchIndex() }
        func getProgressOverview() async throws -> ProgressOverviewResponse {
            ProgressOverviewResponse(progress: [])
        }
        func getSaved() async throws -> [String] { [] }
        func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
            _ = (bookId, saved)
            throw AppError.unauthenticated
        }
    }

    /// A decorator that forwards provenance too — the shape a wrapper in front
    /// of a caching repository must have for its callers to stay honest.
    private struct ProvenanceForwardingRepository: LibraryRepository {
        let base: any LibraryRepository

        func getCatalog() async throws -> [BookCatalogItem] { try await base.getCatalog() }
        func getSearchIndex() async throws -> SearchIndexResponse { try await base.getSearchIndex() }
        func getProgressOverview() async throws -> ProgressOverviewResponse {
            ProgressOverviewResponse(progress: [])
        }
        func getSaved() async throws -> [String] { [] }
        func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
            _ = (bookId, saved)
            throw AppError.unauthenticated
        }
        func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse> {
            try await base.loadSearchIndex()
        }
        func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
            try await base.loadCatalog()
        }
        func refreshCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
            try await base.refreshCatalog()
        }
    }

    private static func store() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
    }

    @Test("a wrapper that forwards only the plain reads reports unknown provenance")
    func forwardingOnlyWrapperLosesProvenance() async throws {
        let offlineBase = GatedSearchRepository(isOffline: true)
        #expect(try await offlineBase.loadSearchIndex().origin == .offlineCache)

        let wrapped = ForwardingOnlyRepository(base: offlineBase)
        #expect(try await wrapped.loadSearchIndex().origin == .unknown)
        #expect(try await wrapped.loadCatalog().origin == .unknown)
    }

    @Test("a wrapper that forwards provenance keeps the offline label intact")
    func provenanceForwardingWrapperPreservesOrigin() async throws {
        let offlineBase = GatedSearchRepository(isOffline: true)
        let wrapped = ProvenanceForwardingRepository(base: offlineBase)

        #expect(try await wrapped.loadSearchIndex().origin == .offlineCache)
        #expect(try await wrapped.loadCatalog().origin == .offlineCache)
    }

    /// Unknown provenance must not be *guessed* into an offline claim: results
    /// are shown, and the banner — a positive statement about freshness — stays
    /// down because nothing supports it. The user is no worse off than before
    /// provenance existed, which is the documented degradation.
    @MainActor
    @Test("unknown provenance shows the results without claiming they are cached")
    func unknownProvenanceWithholdsTheOfflineClaim() async {
        let repo = ForwardingOnlyRepository(
            base: GatedSearchRepository(index: SearchFixtures.index, isOffline: true)
        )
        let model = SearchModel(
            repository: repo,
            kvStore: Self.store(),
            debounceInterval: .zero,
            clock: ManualClock()
        )

        await model.fetch()
        model.applyQueryNow("atomic")

        #expect(model.hasResults)
        #expect(model.isShowingCachedResultsOffline == false)
        #expect(model.searchIssue == nil)
    }

    /// The same model against a provenance-reporting repository does raise the
    /// banner — proving the assertion above is about the missing signal, not
    /// about the banner being unreachable.
    @MainActor
    @Test("forwarded offline provenance still raises the banner")
    func forwardedProvenanceRaisesTheBanner() async {
        let repo = ProvenanceForwardingRepository(
            base: GatedSearchRepository(index: SearchFixtures.index, isOffline: true)
        )
        let model = SearchModel(
            repository: repo,
            kvStore: Self.store(),
            debounceInterval: .zero,
            clock: ManualClock()
        )

        await model.fetch()
        model.applyQueryNow("atomic")

        #expect(model.hasResults)
        #expect(model.isShowingCachedResultsOffline)
    }
}
