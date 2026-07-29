import CoreKit
import Foundation
import LibraryFeature
import Models
import Persistence
import Testing
@testable import AppFeature

/// The signed-out search path, end to end through the guest facade
/// (WP-SEARCH-01 finding 1).
///
/// The offline-honesty mechanism lives in `LibraryFeature`, but a guest never
/// talks to the live repository directly — every read goes through
/// ``GuestPublicLibraryRepository``. A facade that forwards only the plain
/// reads inherits `LibraryRepository`'s `.unknown` provenance default and
/// erases the origin of the caching repository beneath it, so a signed-out user
/// on a plane is shown a months-old disk cache as if it had just synchronized.
/// These tests drive the real ``SearchModel`` through the real facade so the
/// guest scope is covered by the same honesty contract as a member's.
@Suite("Guest search — provenance & lane scope")
struct GuestSearchProvenanceTests {

    // MARK: - Doubles

    /// A cache-first repository in the production offline shape: the read
    /// *succeeds* off the disk cache and reports that it could not be
    /// revalidated. Nothing throws, so offline cannot be inferred from an error.
    private actor OfflineCacheLibraryRepository: LibraryRepository {

        private(set) var searchIndexCalls = 0
        private(set) var catalogCalls = 0
        private(set) var savedCalls = 0
        private(set) var progressCalls = 0
        private(set) var toggleCalls = 0

        private let index = SearchIndexResponse(books: [
            SearchIndexBook(
                bookId: "b-deep-work",
                title: "Deep Work",
                author: "Cal Newport",
                categories: ["Focus"],
                tags: ["focus"],
                cover: nil,
                chapters: [
                    SearchIndexChapter(
                        chapterId: "ch-dw-1", number: 1, title: "Deep Work Is Valuable"
                    ),
                ]
            ),
        ])

        private let catalogItems = [
            BookCatalogItem(
                bookId: "b-catalog-only", title: "Catalog Only", author: "Fallback Author",
                categories: ["Reference"], tags: [], cover: nil,
                variantFamily: .emh, status: "published",
                latestVersion: 1, currentPublishedVersion: 1, updatedAt: ""
            ),
        ]

        func getSearchIndex() async throws -> SearchIndexResponse {
            searchIndexCalls += 1
            return index
        }

        func getCatalog() async throws -> [BookCatalogItem] {
            catalogCalls += 1
            return catalogItems
        }

        func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse> {
            LibraryPayload(value: try await getSearchIndex(), origin: .offlineCache)
        }

        func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
            LibraryPayload(value: try await getCatalog(), origin: .offlineCache)
        }

        func getProgressOverview() async throws -> ProgressOverviewResponse {
            progressCalls += 1
            return ProgressOverviewResponse(progress: [])
        }

        func getSaved() async throws -> [String] {
            savedCalls += 1
            return []
        }

        func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
            toggleCalls += 1
            return []
        }
    }

    private static func store() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
    }

    /// Drains already-released work: waits for a *condition*, never a duration.
    /// The budget is generous because the package suite shares one main actor
    /// under `--parallel`; a satisfied condition returns at once.
    @MainActor
    private static func drain(_ condition: @escaping () -> Bool) async {
        let deadline = ContinuousClock().now + .seconds(20)
        while !condition() {
            if ContinuousClock().now >= deadline {
                Issue.record("drain timed out")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Tests

    @MainActor
    @Test("a signed-out search served from an offline cache says so")
    func guestOfflineSearchIsLabelledCached() async {
        let base = OfflineCacheLibraryRepository()
        let model = SearchModel(
            repository: GuestPublicLibraryRepository(base: base),
            kvStore: Self.store(),
            debounceInterval: .zero
        )

        await model.fetch()
        model.applyQueryNow("deep")

        #expect(model.bookResults.map(\.book.bookId) == ["b-deep-work"])
        #expect(
            model.isShowingCachedResultsOffline,
            "a guest's cached results must be labelled cached, not presented as current"
        )
        #expect(model.loadState == .loaded, "cached results are usable, never an error wall")

        // …and the honest label costs the guest nothing on the private lanes.
        #expect(await base.savedCalls == 0, "guest search must not read the private saved lane")
        #expect(await base.progressCalls == 0, "guest search must not read private progress")
        #expect(await base.toggleCalls == 0)
    }

    @MainActor
    @Test("a guest can retry out of the offline state onto the same query")
    func guestRetryFromOfflineKeepsTheQuery() async {
        let base = OfflineCacheLibraryRepository()
        let model = SearchModel(
            repository: GuestPublicLibraryRepository(base: base),
            kvStore: Self.store(),
            debounceInterval: .zero
        )
        await model.fetch()
        model.applyQueryNow("deep")
        #expect(model.isShowingCachedResultsOffline)

        model.retry()
        await Self.drain { !model.isRetrying }

        #expect(model.committedQuery == "deep", "retry must re-run the guest's SAME query")
        #expect(model.bookResults.map(\.book.bookId) == ["b-deep-work"])
        #expect(await base.savedCalls == 0)
        #expect(await base.progressCalls == 0)
    }

    @Test("the guest facade forwards provenance for both public reads")
    func guestFacadeForwardsProvenance() async throws {
        let base = OfflineCacheLibraryRepository()
        let guest = GuestPublicLibraryRepository(base: base)

        #expect(try await guest.loadSearchIndex().origin == .offlineCache)
        #expect(try await guest.loadCatalog().origin == .offlineCache)
    }

    @Test("forwarding provenance does not open any private lane")
    func guestFacadeStillFailsPrivateLanesClosed() async throws {
        let base = OfflineCacheLibraryRepository()
        let guest = GuestPublicLibraryRepository(base: base)

        #expect(try await guest.getSaved().isEmpty)
        #expect(try await guest.getProgressOverview().progress.isEmpty)
        await #expect(throws: AppError.self) {
            _ = try await guest.toggleSaved(bookId: "b-deep-work", saved: true)
        }
        #expect(await base.savedCalls == 0)
        #expect(await base.progressCalls == 0)
        #expect(await base.toggleCalls == 0)
    }
}
