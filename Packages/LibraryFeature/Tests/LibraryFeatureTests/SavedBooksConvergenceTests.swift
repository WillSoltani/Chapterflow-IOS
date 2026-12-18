import CoreKit
import Fixtures
import Models
import Testing
@testable import LibraryFeature

/// The account's "saved for later" set has exactly ONE owner
/// (``SavedBooksStore``). A save made on Book Detail is the same fact the Home,
/// Library and Discover shelves read, so every screen converges on it with no
/// refresh — the divergence WP-LIB-DETAIL-01 round 2 introduced (a second saved
/// lane on `BookDetailRepository`) cannot come back (finding 1).
@MainActor
@Suite("Saved books — one owner, all screens converge")
struct SavedBooksConvergenceTests {

    static let bookId = "b-atomic-habits"

    /// One composition: one repository, one saved-books owner, four models —
    /// exactly how ``HomeView`` / ``LibraryView`` / ``DiscoverView`` hand their
    /// store to the ``BookDetailView`` they push.
    private struct Composition {
        let repository: FakeLibraryRepository
        let store: SavedBooksStore
        let home: HomeModel
        let library: LibraryModel
        let discover: DiscoverModel
        let detail: BookDetailModel
    }

    private func makeComposition(saved: [String] = []) -> Composition {
        let repository = FakeLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: saved
        )
        let store = SavedBooksStore(repository: repository)
        return Composition(
            repository: repository,
            store: store,
            home: HomeModel(repository: repository, savedBooks: store),
            library: LibraryModel(repository: repository, savedBooks: store),
            discover: DiscoverModel(repository: repository, savedBooks: store),
            detail: BookDetailModel(
                bookId: Self.bookId,
                repository: FakeBookDetailRepository(
                    manifest: BookDetailModelTests.manifest,
                    state: BookDetailModelTests.inProgressState,
                    entitlement: BookDetailModelTests.proEntitlement()
                ),
                savedBooks: store
            )
        )
    }

    private func loadEverything(_ composition: Composition) async {
        await composition.home.fetch()
        await composition.library.fetch()
        await composition.discover.fetch()
        await composition.detail.fetch()
    }

    // MARK: - Detail → shelves

    @Test("saving on Book Detail shows up on Home, Library and Discover with no refresh")
    func detailSaveConvergesOnEveryShelf() async {
        let composition = makeComposition()
        await loadEverything(composition)

        #expect(composition.detail.isSaved == false)
        #expect(!composition.home.savedBookIds.contains(Self.bookId))
        #expect(!composition.library.savedBookIds.contains(Self.bookId))
        #expect(!composition.discover.savedBookIds.contains(Self.bookId))

        await composition.detail.toggleSaved()

        // No refetch of any kind below — the shelves read the same owner.
        #expect(composition.detail.isSaved == true)
        #expect(composition.detail.savedState == .known(true))
        #expect(
            composition.home.savedBookIds.contains(Self.bookId),
            "Home must not keep showing a stale bookmark after a Detail save"
        )
        #expect(composition.library.savedBookIds.contains(Self.bookId))
        #expect(composition.discover.savedBookIds.contains(Self.bookId))
        #expect(composition.home.savedBooks.contains { $0.bookId == Self.bookId })
    }

    @Test("un-saving on Book Detail clears the bookmark on every shelf")
    func detailUnsaveConvergesOnEveryShelf() async {
        let composition = makeComposition(saved: [Self.bookId])
        await loadEverything(composition)
        #expect(composition.detail.isSaved == true)

        await composition.detail.toggleSaved()

        #expect(composition.detail.isSaved == false)
        #expect(!composition.home.savedBookIds.contains(Self.bookId))
        #expect(!composition.library.savedBookIds.contains(Self.bookId))
        #expect(!composition.discover.savedBookIds.contains(Self.bookId))
    }

    // MARK: - Shelves → Detail

    @Test("saving on a shelf shows up on an already-loaded Book Detail")
    func shelfSaveConvergesOnDetail() async {
        let composition = makeComposition()
        await loadEverything(composition)
        #expect(composition.detail.isSaved == false)

        await composition.home.toggleSaved(bookId: Self.bookId)

        #expect(
            composition.detail.isSaved == true,
            "Book Detail must not hold a second copy of the saved fact"
        )
        #expect(composition.library.savedBookIds.contains(Self.bookId))
        #expect(composition.discover.savedBookIds.contains(Self.bookId))
    }

    // MARK: - The write path itself

    @Test("a failed shelf write rolls every screen back together")
    func failedWriteRollsEveryScreenBack() async {
        let composition = makeComposition()
        await loadEverything(composition)

        await composition.repository.setForcedError(.offline)
        await composition.library.toggleSaved(bookId: Self.bookId)

        #expect(!composition.library.savedBookIds.contains(Self.bookId))
        #expect(!composition.home.savedBookIds.contains(Self.bookId))
        #expect(
            composition.detail.isSaved == false,
            "a failed write must not leave a phantom bookmark anywhere"
        )
    }

    @Test("the optimistic flip is visible on every screen while the write is in flight")
    func optimisticFlipIsSharedWhileInFlight() async {
        let repository = GatedSaveRepository(saved: false)
        let store = SavedBooksStore(repository: repository)
        let home = HomeModel(repository: repository, savedBooks: store)
        let detail = BookDetailModel(
            bookId: Self.bookId,
            repository: FakeBookDetailRepository(
                manifest: BookDetailModelTests.manifest,
                state: BookDetailModelTests.inProgressState,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            savedBooks: store
        )
        await detail.fetch()
        await home.fetch()

        await repository.closeGate()
        async let write: SavedBooksStore.WriteOutcome = detail.toggleSaved()
        await repository.waitForWriteInFlight()

        #expect(detail.isSaved == true)
        #expect(
            home.savedBookIds.contains(Self.bookId),
            "the shelves flip with the tap, not one round trip later"
        )

        await repository.openGate()
        _ = await write

        #expect(home.savedBookIds.contains(Self.bookId))
        #expect(await repository.writeLog == [true], "one owner means one write")
    }

    @Test("a guest Home clears the shared owner instead of leaking a saved set")
    func guestResetsTheSharedOwner() async {
        let composition = makeComposition(saved: [Self.bookId])
        await composition.home.fetch()
        #expect(composition.store.hasConfirmedSet)

        let guest = HomeModel(
            repository: composition.repository,
            isGuest: true,
            savedBooks: composition.store
        )
        await guest.fetch()

        #expect(!composition.store.hasConfirmedSet)
        #expect(guest.savedBookIds.isEmpty)
    }
}
