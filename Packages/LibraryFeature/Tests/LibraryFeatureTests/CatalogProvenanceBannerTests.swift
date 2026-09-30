import Foundation
import Testing
import CoreKit
import Models
@testable import LibraryFeature

/// Home, Library and Discover label a catalog by where it came from, and their
/// pull-to-refresh reaches the origin (CR1-thin-feature-correctness-07).
///
/// `LiveLibraryRepository` answers an offline read that has a disk cache
/// SUCCESSFULLY, with origin `.offlineCache` (`LiveLibraryRepository.loadCatalog`).
/// The three models used to call `getCatalog()`, which drops the origin, so their
/// offline banner only ever rose for a thrown `AppError.offline`, a path the live
/// repository does not take once it has a cache. The thrown-offline path is still
/// covered where it always was (`HomeModelSectionsTests`, `LibraryOfflineShelfTests`);
/// these tests add the provenance path beside it.
@Suite("Catalog provenance and refresh — Home, Library, Discover")
@MainActor
struct CatalogProvenanceBannerTests {

    enum Screen: String, CaseIterable, Sendable {
        case home, library, discover
    }

    /// What each model exposes, reduced to what these tests assert, so one test
    /// body covers all three screens.
    struct Harness {
        let fetch: @MainActor () async -> Void
        let refresh: @MainActor () async -> Void
        let isShowingCachedContentOffline: @MainActor () -> Bool
        let catalogRefreshFailed: @MainActor () -> Bool
        let bookIds: @MainActor () -> [String]
        let showsErrorWall: @MainActor () -> Bool
    }

    static func harness(_ screen: Screen, _ repository: any LibraryRepository) -> Harness {
        switch screen {
        case .home:
            let model = HomeModel(repository: repository)
            return Harness(
                fetch: { await model.fetch() },
                refresh: { await model.refresh() },
                isShowingCachedContentOffline: { model.isShowingCachedContentOffline },
                catalogRefreshFailed: { model.catalogRefreshFailed },
                bookIds: { model.books.map(\.bookId) },
                showsErrorWall: { model.loadState.isError }
            )
        case .library:
            let model = LibraryModel(repository: repository)
            return Harness(
                fetch: { await model.fetch() },
                refresh: { await model.refresh() },
                isShowingCachedContentOffline: { model.isShowingCachedContentOffline },
                catalogRefreshFailed: { model.catalogRefreshFailed },
                bookIds: { model.allBooks.map(\.bookId) },
                showsErrorWall: { model.loadState.isError }
            )
        case .discover:
            let model = DiscoverModel(repository: repository)
            return Harness(
                fetch: { await model.fetch() },
                refresh: { await model.refresh() },
                isShowingCachedContentOffline: { model.isShowingCachedContentOffline },
                catalogRefreshFailed: { model.catalogRefreshFailed },
                bookIds: { model.books.map(\.bookId) },
                showsErrorWall: { model.loadState.isError }
            )
        }
    }

    // MARK: - Provenance drives the banner

    @Test(
        "a catalog read's origin decides the offline banner",
        arguments: Screen.allCases, [
            (LibraryDataOrigin.offlineCache, true),
            (LibraryDataOrigin.cache, false),
            (LibraryDataOrigin.network, false),
            (LibraryDataOrigin.unknown, false),
        ]
    )
    func originDrivesBanner(screen: Screen, origin: (LibraryDataOrigin, Bool)) async {
        let repo = ProvenanceCatalogRepository(loadOrigin: origin.0)
        let screenModel = Self.harness(screen, repo)

        await screenModel.fetch()

        #expect(screenModel.bookIds() == ["b-provenance"], "the catalog is shown whatever its origin")
        #expect(
            screenModel.isShowingCachedContentOffline() == origin.1,
            "origin \(origin.0) on \(screen): banner must be \(origin.1)"
        )
        #expect(!screenModel.showsErrorWall())
    }

    @Test("a later network answer clears an offline-cache banner", arguments: Screen.allCases)
    func networkClearsBanner(screen: Screen) async {
        let repo = ProvenanceCatalogRepository(loadOrigin: .offlineCache)
        let screenModel = Self.harness(screen, repo)
        await screenModel.fetch()
        #expect(screenModel.isShowingCachedContentOffline())

        await repo.setLoadOrigin(.network)
        await screenModel.fetch()

        #expect(!screenModel.isShowingCachedContentOffline())
    }

    // MARK: - Pull-to-refresh reaches the origin

    @Test("refresh takes the repository's refresh path, never the cache-first read", arguments: Screen.allCases)
    func refreshUsesRefreshPath(screen: Screen) async {
        let repo = ProvenanceCatalogRepository(loadOrigin: .cache)
        let screenModel = Self.harness(screen, repo)
        await screenModel.fetch()
        #expect(await repo.loadCalls == 1)
        #expect(await repo.refreshCalls == 0)

        await screenModel.refresh()

        #expect(await repo.refreshCalls == 1, "pull-to-refresh must reach refreshCatalog()")
        #expect(await repo.loadCalls == 1, "pull-to-refresh must not be answered by the cache-first read")
        #expect(!screenModel.isShowingCachedContentOffline())
    }

    @Test("a refresh the origin refuses keeps the catalog and says so, without claiming offline", arguments: Screen.allCases)
    func refusedRefreshKeepsContent(screen: Screen) async {
        let repo = ProvenanceCatalogRepository(loadOrigin: .cache)
        let screenModel = Self.harness(screen, repo)
        await screenModel.fetch()
        #expect(!screenModel.catalogRefreshFailed())

        await repo.setRefreshError(.server(code: "internal", message: "down", requestId: nil))
        await screenModel.refresh()

        #expect(screenModel.bookIds() == ["b-provenance"], "the confirmed catalog stays on screen")
        #expect(!screenModel.showsErrorWall(), "a refused refresh never replaces good content with an error wall")
        #expect(screenModel.catalogRefreshFailed(), "the refresh gesture must not end in silence")
        #expect(!screenModel.isShowingCachedContentOffline(), "a 500 is not offline")

        // The next successful read clears the notice.
        await repo.setRefreshError(nil)
        await screenModel.refresh()
        #expect(!screenModel.catalogRefreshFailed())
    }

    @Test("an offline refresh keeps the catalog behind the offline banner", arguments: Screen.allCases)
    func offlineRefreshKeepsContent(screen: Screen) async {
        let repo = ProvenanceCatalogRepository(loadOrigin: .cache)
        let screenModel = Self.harness(screen, repo)
        await screenModel.fetch()

        await repo.setRefreshError(.offline)
        await screenModel.refresh()

        #expect(screenModel.bookIds() == ["b-provenance"])
        #expect(!screenModel.showsErrorWall())
        #expect(screenModel.isShowingCachedContentOffline())
        #expect(!screenModel.catalogRefreshFailed())
    }

    @Test("a refused refresh with nothing on screen is the lane's error, not a notice", arguments: Screen.allCases)
    func refusedRefreshWithNothingShown(screen: Screen) async {
        let repo = ProvenanceCatalogRepository(loadOrigin: .cache)
        await repo.setRefreshError(.server(code: "internal", message: "down", requestId: nil))
        let screenModel = Self.harness(screen, repo)

        await screenModel.refresh()

        #expect(screenModel.showsErrorWall())
        #expect(!screenModel.catalogRefreshFailed())
    }

    // MARK: - The views' pull-to-refresh calls the refresh path

    /// The `.refreshable` closures are view code the package host cannot
    /// drive, so this reads them: each of the three screens' pull-to-refresh
    /// must call `model.refresh()`, the path the tests above pin, and none may
    /// call the cache-first `model.fetch()`.
    @Test("Home, Library and Discover pull-to-refresh call model.refresh()", arguments: [
        "HomeView.swift", "LibraryView.swift", "DiscoverView.swift",
    ])
    func viewsRefreshThroughRefreshPath(file: String) throws {
        let source = try Self.viewSource(file)
        let refreshables = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix(".refreshable") }
        #expect(refreshables == [".refreshable { await model.refresh() }"], "\(file): \(refreshables)")
    }

    nonisolated static func viewSource(_ file: String) throws -> String {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LibraryFeatureTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // LibraryFeature package
            .appendingPathComponent("Sources/LibraryFeature/Views")
        return try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
    }
}

// MARK: - Double

/// A catalog repository that reports a configurable provenance and counts which
/// read path each caller took.
actor ProvenanceCatalogRepository: LibraryRepository {
    private(set) var loadCalls = 0
    private(set) var refreshCalls = 0
    private var loadOrigin: LibraryDataOrigin
    private var refreshError: AppError?

    private let catalog = [
        BookCatalogItem(
            bookId: "b-provenance", title: "Provenance", author: "A. Author",
            categories: ["Focus"], tags: [], cover: nil, variantFamily: .emh
        ),
    ]

    init(loadOrigin: LibraryDataOrigin) {
        self.loadOrigin = loadOrigin
    }

    func setLoadOrigin(_ origin: LibraryDataOrigin) { loadOrigin = origin }
    func setRefreshError(_ error: AppError?) { refreshError = error }

    func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        loadCalls += 1
        return LibraryPayload(value: catalog, origin: loadOrigin)
    }

    func refreshCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        refreshCalls += 1
        if let refreshError { throw refreshError }
        return LibraryPayload(value: catalog, origin: .network)
    }

    func getCatalog() async throws -> [BookCatalogItem] { catalog }
    func getProgressOverview() async throws -> ProgressOverviewResponse { ProgressOverviewResponse(progress: []) }
    func getSaved() async throws -> [String] { [] }
    func toggleSaved(bookId: String, saved: Bool) async throws -> [String] { [] }
    func getSearchIndex() async throws -> SearchIndexResponse { SearchIndexResponse(books: []) }
}
