import Testing
@testable import LibraryFeature
import Fixtures
import Models
import CoreKit
import Persistence

// MARK: - WP-DISCOVER-01 — Discover lane fault isolation (CF-040)

/// Discover has one public lane (catalog) and one private lane (saved). The
/// private lane must never blank the public shelves, cached shelves survive a
/// transient failure, per-lane retry is isolated, and guests never touch the
/// private lane.
@Suite("DiscoverModel — section fault isolation (WP-DISCOVER-01)")
@MainActor
struct DiscoverModelFaultIsolationTests {

    @Test("a saved-lane failure never blanks the public shelves")
    func savedFailureKeepsShelves() async {
        let repo = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: Fixtures.savedBookIds,
            savedError: .forbidden
        )
        let model = DiscoverModel(repository: repo)
        await model.fetch()

        #expect(!model.books.isEmpty)
        #expect(!model.popularBooks.isEmpty)
        #expect(model.catalogState == .loaded)
        if case .error = model.loadState {
            Issue.record("saved-lane failure leaked into the whole-screen error state")
        }
        #expect(model.savedState.isError)
    }

    @Test("guest Discover renders the catalog and never requests saved")
    func guestNoSavedLane() async {
        let repo = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: Fixtures.savedBookIds,
            savedError: .unauthenticated
        )
        let model = DiscoverModel(repository: repo, userInterests: [], isGuest: true)
        await model.fetch()

        #expect(!model.books.isEmpty)
        #expect(model.catalogState == .loaded)
        #expect(model.savedState == .idle)
        #expect(model.savedBookIds.isEmpty)
        let savedCalls = await repo.savedCalls
        #expect(savedCalls == 0)
    }

    @Test("DiscoverView public init forwards guest scope to its model (choke point)")
    func viewInitForwardsGuestScope() async {
        let repo = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: Fixtures.savedBookIds,
            savedError: .unauthenticated
        )
        // Build through the PUBLIC init a signed-out surface would use. Before the
        // fix this defaulted isGuest:false, the model called getSaved(), and the
        // private saved lane went .error — rendering savedLaneErrorRow to a guest.
        let view = DiscoverView(
            repository: repo,
            bookDetailRepository: PreviewData.bookDetailFreeLocked,
            preferences: AppPreferences(keyPrefix: "test.discover-guest."),
            store: KeyValueStore(keyPrefix: "test.discover-guest."),
            isGuest: true
        )
        await view.testModel.fetch()

        #expect(!view.testModel.books.isEmpty)
        #expect(view.testModel.catalogState == .loaded)
        #expect(view.testModel.savedState == .idle)
        #expect(!view.testModel.savedState.isError)
        let savedCalls = await repo.savedCalls
        #expect(savedCalls == 0)
    }

    /// A NON-offline transient failure on a REFRESH that already retains saved
    /// IDs must not render the inline saved-error row: the shelf cards still show
    /// correct bookmarks, so the row would be a false-failure message over valid
    /// content (AGENTS §3/§15). The lane still records the error (retryable); only
    /// the contradicting row is suppressed.
    @Test("a non-offline saved refresh failure keeps the row quiet over retained state")
    func nonOfflineSavedRefreshFailureKeepsRowQuiet() async {
        let repo = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: Fixtures.savedBookIds
        )
        let model = DiscoverModel(repository: repo)
        await model.fetch()
        #expect(!model.savedBookIds.isEmpty)
        let cachedSaved = model.savedBookIds

        await repo.setSavedError(.server(code: "boom", message: "saved down", requestId: nil))
        await model.retrySaved()

        // Retained saved state — the bookmarks stay correct.
        #expect(model.savedBookIds == cachedSaved)
        // The lane records the error…
        #expect(model.savedState.isError)
        // …but the inline row stays quiet over the still-correct bookmarks.
        #expect(!model.shouldShowSavedError)
    }

    /// The complement: a saved-lane failure with NO retained saved state DOES
    /// surface the inline row (first load over an empty saved set).
    @Test("a saved-lane failure with no retained state surfaces the row")
    func emptySavedFailureSurfacesRow() async {
        let repo = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: Fixtures.savedBookIds,
            savedError: .server(code: "x", message: "down", requestId: nil)
        )
        let model = DiscoverModel(repository: repo)
        await model.fetch()

        #expect(model.savedBookIds.isEmpty)
        #expect(model.savedState.isError)
        #expect(model.shouldShowSavedError)
    }

    @Test("retrying the saved lane does not re-request the catalog")
    func retrySavedIsolated() async {
        let repo = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: Fixtures.savedBookIds,
            savedError: .forbidden
        )
        let model = DiscoverModel(repository: repo)
        await model.fetch()
        #expect(model.savedState.isError)

        let catalogBefore = await repo.catalogCalls
        await repo.setSavedError(nil)
        await model.retrySaved()

        let catalogAfter = await repo.catalogCalls
        #expect(catalogAfter == catalogBefore)
        #expect(model.savedState == .loaded)
    }

    @Test("a stale catalog completion cannot overwrite a newer Discover refresh")
    func staleCatalogDoesNotOverwrite() async {
        let v1 = Fixtures.books
        let v2 = Array(Fixtures.books.prefix(1))
        let repo = FaultInjectingLibraryRepository(catalog: v1, savedBookIds: Fixtures.savedBookIds)
        let model = DiscoverModel(repository: repo)

        await repo.armCatalogHold()
        let fetch1 = Task { await model.fetch() }
        await repo.waitForCatalogHold()

        await repo.setCatalog(v2)
        await model.fetch()
        #expect(model.books.count == v2.count)

        await repo.releaseCatalog()
        await fetch1.value
        #expect(model.books.count == v2.count)
    }
}
