import CoreKit
import Fixtures
import Models
import Persistence
import Testing
@testable import LibraryFeature

/// Library's saved lane is a lane, not the screen.
///
/// Two failures of the same class were reachable through the Library tab:
///
/// 1. A saved lane that never confirmed a set still rendered the "Saved" filter
///    chip. Tapping it filtered the catalog against an EMPTY `savedBookIds` —
///    which in that state means *unknown*, not *none* — and the screen answered
///    "No Results for 'saved books'" with search copy. The app stated the
///    account has no saved books at the one moment it provably did not know.
/// 2. A non-offline saved-lane failure (500 / 401 on `GET /book/me/saved`) was
///    folded into the screen-level state, so the whole Library tab — cached
///    catalog and server-confirmed bookmarks included — was replaced by an
///    error wall over a lane that is not the catalog.
///
/// Both violate AGENTS §15 ("valid cached content is not erased by a transient
/// failure", "independent sections may degrade independently"). `HomeModel` and
/// `DiscoverModel` already isolate the private lanes this way; these tests pin
/// the same contract on `LibraryModel`.
@MainActor
@Suite("Library — the saved lane degrades on its own")
struct LibrarySavedLaneIsolationTests {

    static let savedBookId = "b-atomic-habits"

    private func preferences() -> AppPreferences {
        AppPreferences(keyPrefix: "test.library-saved-lane.")
    }

    private func keyValueStore() -> KeyValueStore {
        KeyValueStore(keyPrefix: "test.library-saved-lane.")
    }

    // MARK: - 1. An unknown saved set is never reported as "none saved"

    @Test("an unknown saved set hides the Saved filter instead of answering 'No Results'")
    func unknownSavedSetHidesTheSavedFilter() async {
        // Cached catalog on screen, saved lane offline, nothing ever confirmed —
        // exactly the state the offline hardening produces.
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: [Self.savedBookId],
            savedError: .offline
        )
        let model = LibraryModel(repository: repository)

        await model.fetch()

        #expect(model.allBooks.count == Fixtures.books.count, "the catalog loaded fine")
        #expect(!model.canToggleSaved, "no server answer, so the set is unknown")
        #expect(!model.canFilterBySaved, "an unknown set cannot be filtered on")

        // Even if the filter flag is set (a stale selection, a restored state),
        // the screen must not silently claim the account saved nothing.
        model.showSavedOnly = true
        #expect(!model.isSavedFilterActive)
        #expect(
            model.filteredBooks.count == Fixtures.books.count,
            "an unknown saved set must never collapse the shelf into an empty result"
        )
        // The failure is surfaced where it happened, with a retry.
        #expect(model.shouldShowSavedError)
    }

    @Test("the Library view drops the Saved chip exactly when the set is unknown")
    func savedChipFollowsTheKnownSet() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: [Self.savedBookId],
            savedError: .offline
        )
        let view = LibraryView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore()
        )
        let model = view.testModel
        await model.fetch()

        #expect(!view.showsSavedFilterChip, "a filter over an unknown set is not offered")

        await repository.setSavedError(nil)
        await model.retrySaved()

        #expect(model.canToggleSaved)
        #expect(view.showsSavedFilterChip, "a confirmed set brings the filter back")
        model.showSavedOnly = true
        #expect(model.filteredBooks.map(\.bookId) == [Self.savedBookId])
    }

    @Test("a guest is offered no Saved filter and no saved-lane error")
    func guestHasNoSavedLane() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedError: .unauthenticated
        )
        let view = LibraryView(
            repository: repository,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore(),
            isGuest: true
        )
        let model = view.testModel

        await model.fetch()

        #expect(model.loadState == .loaded, "the public catalog is a guest's whole screen")
        #expect(model.savedState == .idle, "the private lane is absent, not failed")
        #expect(!model.shouldShowSavedError)
        #expect(!view.showsSavedFilterChip)
        #expect(await repository.savedCalls == 0, "a guest never asks for a private lane")
    }

    @Test("an account that saved nothing still gets the filter and its empty state")
    func confirmedEmptySetKeepsTheFilter() async {
        let repository = FakeLibraryRepository(catalog: Fixtures.books, savedBookIds: [])
        let model = LibraryModel(repository: repository)

        await model.fetch()
        model.showSavedOnly = true

        // An empty answer IS an answer: the filter is offered, applies, and the
        // empty result is the truth about the account.
        #expect(model.canFilterBySaved)
        #expect(model.isSavedFilterActive)
        #expect(model.filteredBooks.isEmpty)
    }

    // MARK: - 2. A saved-lane failure never blanks the cached catalog

    @Test("a 500 on the saved lane keeps the catalog and reports itself")
    func serverFailureOnSavedLaneKeepsCatalog() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: [Self.savedBookId]
        )
        let model = LibraryModel(repository: repository)
        await model.fetch()
        #expect(model.savedBookIds == [Self.savedBookId])

        await repository.setSavedError(.server(code: "internal", message: "boom", requestId: nil))
        await model.fetch()

        #expect(model.loadState == .loaded, "the catalog lane is healthy; the screen stays")
        #expect(model.allBooks.count == Fixtures.books.count)
        #expect(model.savedBookIds == [Self.savedBookId], "confirmed bookmarks survive")
        #expect(model.savedState.isError, "the lane still records its failure")
        #expect(model.canToggleSaved, "the confirmed set is still writable")
        // Bookmarks are visibly correct, so no false-failure row over them.
        #expect(!model.shouldShowSavedError)
        #expect(!model.isShowingCachedContentOffline, "a 500 is not offline")
    }

    @Test("an unauthenticated saved lane with nothing confirmed shows a lane row, not a wall")
    func unauthorizedSavedLaneShowsLaneRow() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedError: .unauthenticated
        )
        let model = LibraryModel(repository: repository)

        await model.fetch()

        #expect(model.loadState == .loaded)
        #expect(model.allBooks.count == Fixtures.books.count)
        #expect(model.shouldShowSavedError)
        #expect(!model.canFilterBySaved)
    }

    @Test("retrying the saved lane reloads only that lane")
    func retrySavedIsLaneScoped() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: [Self.savedBookId],
            savedError: .server(code: "internal", message: "boom", requestId: nil)
        )
        let model = LibraryModel(repository: repository)
        await model.fetch()
        let catalogCallsAfterFetch = await repository.catalogCalls

        await repository.setSavedError(nil)
        await model.retrySaved()

        #expect(await repository.catalogCalls == catalogCallsAfterFetch, "catalog untouched")
        #expect(model.savedState == .loaded)
        #expect(model.savedBookIds == [Self.savedBookId])
        #expect(!model.shouldShowSavedError)
    }

    @Test("a catalog failure still shows the screen-level error wall")
    func catalogFailureStillWalls() async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            catalogError: .server(code: "internal", message: "boom", requestId: nil)
        )
        let model = LibraryModel(repository: repository)

        await model.fetch()

        #expect(model.catalogState.isError)
        #expect(model.loadState.isError, "the catalog IS the screen")
    }
}
