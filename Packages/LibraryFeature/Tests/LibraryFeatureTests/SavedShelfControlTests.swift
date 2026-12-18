import CoreKit
import Fixtures
import Models
import Persistence
import Testing
@testable import LibraryFeature

/// A shelf bookmark must never be a control that does nothing.
///
/// The saved set is only writable once the server has confirmed it
/// (``SavedBooksStore/hasConfirmedSet``): before that there is no value to flip,
/// so `toggle` reports `.notLoaded` and no write is issued. Book Detail already
/// hides its toolbar bookmark in exactly that state (`canToggleSaved`); the
/// shelves must do the same, or a failed saved lane leaves every card with a
/// bookmark that produces no flip, no request and no error (AGENTS §3 — no
/// visible control that is unwired).
///
/// The honest surface in that state is the lane's own inline error + retry row
/// (`shouldShowSavedError`), which these tests assert is present.
@MainActor
@Suite("Saved shelves — no dead bookmark controls")
struct SavedShelfControlTests {

    static let bookId = "b-atomic-habits"

    private func failingSavedRepository() -> FaultInjectingLibraryRepository {
        FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: [],
            savedError: .offline
        )
    }

    private func preferences() -> AppPreferences {
        AppPreferences(keyPrefix: "test.saved-shelf-control.")
    }

    private func keyValueStore() -> KeyValueStore {
        KeyValueStore(keyPrefix: "test.saved-shelf-control.")
    }

    // MARK: - Home

    @Test("Home hides the bookmark when the saved lane never confirmed a set")
    func homeHidesSaveControlWhenSavedLaneFailed() async {
        let repository = failingSavedRepository()
        let view = HomeView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore()
        )
        let model = view.testModel
        await model.fetch()

        // The public catalog is fine; only the private saved lane failed.
        #expect(model.catalogState == .loaded)
        #expect(model.savedState.isError)
        #expect(!model.canToggleSaved, "nothing was confirmed, so there is nothing to flip")
        #expect(
            view.saveAction(for: Self.bookId) == nil,
            "a bookmark that cannot write must not be rendered at all"
        )
        // The failure is still surfaced with a retry — the screen is not silent.
        #expect(model.shouldShowSavedError)
    }

    @Test("a Home save tap with no confirmed set issues no write and says so")
    func homeToggleReportsNotLoadedAndWritesNothing() async {
        let repository = failingSavedRepository()
        let model = HomeModel(repository: repository)
        await model.fetch()

        let outcome = await model.toggleSaved(bookId: Self.bookId)

        #expect(outcome == .notLoaded)
        #expect(await repository.toggleCalls == 0, "a dead tap must not reach the network either")
        #expect(!model.savedBookIds.contains(Self.bookId))
    }

    @Test("retrying the saved lane brings the Home bookmark back")
    func homeSaveControlReturnsAfterRetry() async {
        let repository = failingSavedRepository()
        let view = HomeView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore()
        )
        let model = view.testModel
        await model.fetch()
        #expect(view.saveAction(for: Self.bookId) == nil)

        await repository.setSavedError(nil)
        await model.retrySaved()

        #expect(model.canToggleSaved)
        #expect(view.saveAction(for: Self.bookId) != nil)

        await model.toggleSaved(bookId: Self.bookId)
        #expect(model.savedBookIds.contains(Self.bookId))
        #expect(await repository.toggleCalls == 1)
    }

    // MARK: - Discover

    @Test("Discover hides shelf bookmarks when the saved lane never confirmed a set")
    func discoverHidesSaveControlWhenSavedLaneFailed() async {
        let repository = failingSavedRepository()
        let view = DiscoverView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore()
        )
        let model = view.testModel
        await model.fetch()

        #expect(model.catalogState == .loaded)
        #expect(model.savedState.isError)
        #expect(!model.canToggleSaved)
        #expect(view.saveAction(for: Self.bookId) == nil)
        #expect(model.shouldShowSavedError)

        let outcome = await model.toggleSaved(bookId: Self.bookId)
        #expect(outcome == .notLoaded)
        #expect(await repository.toggleCalls == 0)
    }

    // MARK: - Library

    @Test("Library hides the bookmark when the catalog+saved load failed")
    func libraryHidesSaveControlWhenLoadFailed() async {
        let repository = failingSavedRepository()
        let view = LibraryView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore()
        )
        let model = view.testModel
        await model.fetch()

        #expect(!model.canToggleSaved)
        #expect(view.saveAction(for: Self.bookId) == nil)

        let outcome = await model.toggleSaved(bookId: Self.bookId)
        #expect(outcome == .notLoaded)
        #expect(await repository.toggleCalls == 0)
    }

    // MARK: - Guests

    @Test("a guest keeps the bookmark only while it is wired to the auth gate")
    func guestSaveControlFollowsTheAuthGate() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview
        )
        var gateOpened = 0
        let gated = HomeView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore(),
            isGuest: true,
            onRequireAuth: { gateOpened += 1 }
        )
        await gated.testModel.fetch()
        // A guest never confirms a saved set, but the tap DOES something: it
        // opens the auth gate, so the control stays.
        #expect(!gated.testModel.canToggleSaved)
        let action = gated.saveAction(for: Self.bookId)
        #expect(action != nil)
        action?()
        #expect(gateOpened == 1)

        let ungated = HomeView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore(),
            isGuest: true
        )
        await ungated.testModel.fetch()
        #expect(
            ungated.saveAction(for: Self.bookId) == nil,
            "with no auth gate to open, a guest bookmark would be a dead control"
        )
    }

    // MARK: - The hoisting seam (one owner per composition, not per tab)

    @Test("every tab view accepts an injected saved-books owner")
    func viewsAcceptAHoistedSavedStore() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: [Self.bookId]
        )
        let store = SavedBooksStore(repository: repository)

        let home = HomeView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore(),
            savedBooks: store
        )
        let library = LibraryView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore(),
            savedBooks: store
        )
        let discover = DiscoverView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore(),
            savedBooks: store
        )

        #expect(home.testModel.savedBooksStore === store)
        #expect(library.testModel.savedBooksStore === store)
        #expect(discover.testModel.savedBooksStore === store)

        // One load through the hoisted owner is visible on all three tabs at
        // once — the convergence the per-tab default cannot give.
        await home.testModel.fetch()
        #expect(library.testModel.savedBookIds.contains(Self.bookId))
        #expect(discover.testModel.savedBookIds.contains(Self.bookId))
    }
}
