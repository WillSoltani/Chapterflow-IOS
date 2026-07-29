import CoreKit
import Fixtures
import Models
import Testing
@testable import LibraryFeature

/// What a reader sees on the shelves when a refresh cannot reach the server.
///
/// The saved lane going offline is a *transient* failure: the catalog stays,
/// every confirmed bookmark stays, the save control stays usable, and the quiet
/// offline banner — not an error wall, not a silently emptied shelf — is what
/// the screen says about it (AGENTS §15, DESIGN_LANGUAGE_SPEC §State
/// treatments). An account that genuinely saved nothing is a different fact and
/// still renders its designed empty state.
@MainActor
@Suite("Shelves — an offline refresh keeps what the server confirmed")
struct LibraryOfflineShelfTests {

    static let savedBookId = "b-atomic-habits"

    // MARK: - Library

    @Test("Library: an offline saved lane keeps bookmarks, catalog and the banner")
    func libraryOfflineSavedLaneKeepsShelf() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: [Self.savedBookId]
        )
        let model = LibraryModel(repository: repository)
        await model.fetch()
        #expect(model.savedBookIds == [Self.savedBookId])

        await repository.setSavedError(.offline)
        await model.fetch()

        #expect(model.savedBookIds == [Self.savedBookId])
        #expect(model.allBooks.count == Fixtures.books.count)
        #expect(model.loadState == .loaded)
        #expect(model.isShowingCachedContentOffline)
        // The confirmed value survived, so the bookmark stays a real control.
        #expect(model.canToggleSaved)
    }

    @Test("Library: an offline catalog refresh keeps the cached shelf behind the banner")
    func libraryOfflineCatalogKeepsCachedShelf() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: [Self.savedBookId]
        )
        let model = LibraryModel(repository: repository)
        await model.fetch()

        await repository.setCatalogError(.offline)
        await model.fetch()

        #expect(model.allBooks.count == Fixtures.books.count)
        #expect(model.loadState == .loaded)
        #expect(model.isShowingCachedContentOffline)
    }

    @Test("Library: a cold offline start with nothing cached still shows the error wall")
    func libraryColdOfflineStartErrors() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            catalogError: .offline,
            savedError: .offline
        )
        let model = LibraryModel(repository: repository)

        await model.fetch()

        #expect(isError(model.loadState))
        #expect(!model.isShowingCachedContentOffline)
        // Nothing was ever confirmed, so no bookmark is drawn (AGENTS §3).
        #expect(!model.canToggleSaved)
    }

    /// Contract CHANGED deliberately (round 4): a non-offline saved-lane failure
    /// used to be folded into the screen state, so a 500 on `GET /book/me/saved`
    /// replaced the whole tab — cached catalog and confirmed bookmarks included —
    /// with an error wall. That erased valid content over a lane that is not the
    /// catalog (AGENTS §15). The saved lane now degrades on its own, exactly as
    /// it does on Home and Discover; a CATALOG failure still walls the screen
    /// (`libraryCatalogFailureStillErrors`), because the catalog IS the screen.
    @Test("Library: a non-offline saved failure degrades the lane, not the tab")
    func librarySavedServerFailureSparesTheCatalog() async {
        let repository = FaultInjectingLibraryRepository(catalog: Fixtures.books)
        let model = LibraryModel(repository: repository)
        await model.fetch()

        await repository.setSavedError(.server(code: "internal", message: "boom", requestId: nil))
        await model.fetch()

        #expect(!isError(model.loadState))
        #expect(model.allBooks.count == Fixtures.books.count)
        #expect(model.savedState.isError, "the failure is recorded on the lane that had it")
        #expect(!model.isShowingCachedContentOffline)
    }

    @Test("Library: a catalog failure still shows the whole-screen error wall")
    func libraryCatalogFailureStillErrors() async {
        let repository = FaultInjectingLibraryRepository(catalog: Fixtures.books)
        let model = LibraryModel(repository: repository)
        await model.fetch()

        await repository.setCatalogError(
            .server(code: "internal", message: "boom", requestId: nil))
        await model.fetch()

        #expect(isError(model.loadState))
        #expect(!model.isShowingCachedContentOffline)
    }

    @Test("Library: an account that saved nothing renders the empty saved filter")
    func libraryGenuinelyEmptySavedSet() async {
        let repository = FakeLibraryRepository(catalog: Fixtures.books, savedBookIds: [])
        let model = LibraryModel(repository: repository)

        await model.fetch()
        model.showSavedOnly = true

        #expect(model.loadState == .loaded)
        #expect(!model.isShowingCachedContentOffline)
        #expect(model.savedBookIds.isEmpty)
        #expect(model.filteredBooks.isEmpty)
        // An empty answer IS a server answer: the control is honest and usable.
        #expect(model.canToggleSaved)
    }

    @Test("Library: reconnecting converges on server truth")
    func libraryReconnectConverges() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: [Self.savedBookId]
        )
        let model = LibraryModel(repository: repository)
        await model.fetch()
        await repository.setSavedError(.offline)
        await model.fetch()

        await repository.setSavedError(nil)
        _ = try? await repository.toggleSaved(bookId: "b-deep-work", saved: true)
        await model.fetch()

        #expect(model.savedBookIds == [Self.savedBookId, "b-deep-work"])
        #expect(!model.isShowingCachedContentOffline)
        #expect(model.loadState == .loaded)
    }

    // MARK: - Home

    @Test("Home: an offline refresh keeps saved books and Continue Reading")
    func homeOfflineRefreshKeepsPrivateLanes() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: [Self.savedBookId]
        )
        let model = HomeModel(repository: repository)
        await model.fetch()
        let continueReadingCount = model.continueReadingBooks.count
        #expect(continueReadingCount > 0)

        await repository.setCatalogError(.offline)
        await repository.setProgressError(.offline)
        await repository.setSavedError(.offline)
        await model.fetch()

        #expect(model.savedBookIds == [Self.savedBookId])
        #expect(model.savedBooks.count == 1)
        #expect(model.continueReadingBooks.count == continueReadingCount)
        #expect(model.isShowingCachedContentOffline)
        // No false-failure rows above content that is plainly still there.
        #expect(!model.shouldShowSavedError)
        #expect(!model.shouldShowProgressError)
        #expect(model.canToggleSaved)
    }

    // MARK: - Discover

    @Test("Discover: an offline refresh keeps the saved bookmarks")
    func discoverOfflineRefreshKeepsBookmarks() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: [Self.savedBookId]
        )
        let model = DiscoverModel(repository: repository)
        await model.fetch()

        await repository.setSavedError(.offline)
        await model.fetch()

        #expect(model.savedBookIds == [Self.savedBookId])
        #expect(model.canToggleSaved)
    }

    // MARK: - Helpers

    private func isError(_ state: LibraryModel.LoadState) -> Bool {
        if case .error = state { return true }
        return false
    }
}
