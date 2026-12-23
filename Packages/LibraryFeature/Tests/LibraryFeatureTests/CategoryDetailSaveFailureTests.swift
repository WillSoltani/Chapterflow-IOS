import CoreKit
import Fixtures
import Models
import Persistence
import SwiftUI
import Testing
@testable import LibraryFeature

/// A failed save must be answered on the screen the tap was made on
/// (WP-LIB-DETAIL-01).
///
/// ``CategoryDetailView`` renders a live bookmark wired to the PRESENTING
/// screen's save handler, and Home / Library / Discover each reach it through
/// normal navigation ("See All" on a shelf, a category chip, the browser). But
/// each root screen renders `saveFailureNotice` inside its own scroll content,
/// which is behind the pushed category screen. So a reader who tapped a bookmark
/// on a category screen while offline — or with a revoked session, or against a
/// 500 — watched it flip, snap back to server truth, and got no explanation
/// until they popped back, where the notice then answered a tap made on a screen
/// they had already left.
///
/// These tests hold the pushed screen to the same standard as the three shelves:
/// the same designed treatment (``ShelfSaveFailureNotice``), the same four
/// scenarios, and a retry that re-drives THAT write (AGENTS §3 truthful states,
/// §14 "success follows real success", §15 saved state rolls back truthfully).
@MainActor
@Suite("Category detail — a failed save is surfaced where the tap happened")
struct CategoryDetailSaveFailureTests {

    static let bookId = "b-atomic-habits"
    /// A real fixture category that contains ``bookId``.
    static let category = "Productivity"

    /// Every root screen that can push a category screen. Each owns its own view
    /// and model type but must reach the identical conclusion, so every scenario
    /// runs against all three.
    enum Presenter: String, CaseIterable, Sendable {
        case home, library, discover
    }

    /// One root screen plus the category screen it actually pushes.
    @MainActor
    struct PushedScreen {
        let model: any ShelfSaveFailureTests.SaveFailureSubject
        let categoryDetail: @MainActor (String) -> CategoryDetailView
    }

    // MARK: - Harness

    private func preferences() -> AppPreferences {
        AppPreferences(keyPrefix: "test.category-save-failure.")
    }

    private func keyValueStore() -> KeyValueStore {
        KeyValueStore(keyPrefix: "test.category-save-failure.")
    }

    /// A repository whose saved lane READS fine (so the bookmark is live) and
    /// whose saved WRITE fails — the exact shape of a shelf save failure.
    private func repository(writeFails error: AppError?) -> FaultInjectingLibraryRepository {
        FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: [],
            toggleError: error
        )
    }

    /// Builds the real root screen and hands back the category screen it pushes,
    /// so the assertions run against the app's own wiring rather than a
    /// hand-assembled ``CategoryDetailView``.
    private func screen(
        _ presenter: Presenter,
        repository: FaultInjectingLibraryRepository,
        savedBooks: SavedBooksStore? = nil
    ) -> PushedScreen {
        switch presenter {
        case .home:
            let view = HomeView(
                repository: repository,
                bookDetailRepository: PreviewData.bookDetailInProgress,
                preferences: preferences(),
                store: keyValueStore(),
                savedBooks: savedBooks
            )
            return PushedScreen(model: view.testModel) { view.categoryDetailView(for: $0) }
        case .library:
            let view = LibraryView(
                repository: repository,
                bookDetailRepository: PreviewData.bookDetailInProgress,
                preferences: preferences(),
                store: keyValueStore(),
                savedBooks: savedBooks
            )
            return PushedScreen(model: view.testModel) { view.categoryDetailView(for: $0) }
        case .discover:
            let view = DiscoverView(
                repository: repository,
                bookDetailRepository: PreviewData.bookDetailInProgress,
                preferences: preferences(),
                store: keyValueStore(),
                savedBooks: savedBooks
            )
            return PushedScreen(model: view.testModel) { view.categoryDetailView(for: $0) }
        }
    }

    // MARK: - The channel exists at all

    @Test("the pushed category screen has a channel for a failed save at all")
    func categoryScreenCarriesSaveFailureChannel() {
        let view = CategoryDetailView(
            category: Self.category,
            books: Fixtures.books,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore()
        )
        let labels = Set(Mirror(reflecting: view).children.compactMap(\.label))
        #expect(
            labels.contains("saveFailure"),
            "the pushed screen cannot render a failed save it is never handed"
        )
        #expect(
            labels.contains("onRetrySave"),
            "the pushed screen cannot offer a retry it is never handed"
        )
    }

    // MARK: - Failed write

    @Test(
        "a failed save is surfaced on the pushed screen, not only on the one behind it",
        arguments: Presenter.allCases
    )
    func failedSaveReachesThePushedScreen(_ presenter: Presenter) async throws {
        let repository = repository(writeFails: .server(code: "boom", message: "boom", requestId: nil))
        let screen = screen(presenter, repository: repository)
        await screen.model.fetch()

        #expect(screen.model.canToggleSaved, "the saved lane read fine, so the bookmark is live")
        #expect(
            screen.categoryDetail(Self.category).saveFailureNotice == nil,
            "nothing has failed yet"
        )

        await screen.model.toggleSaved(bookId: Self.bookId)

        let pushed = screen.categoryDetail(Self.category)
        let notice = try #require(
            pushed.saveFailureNotice,
            "\(presenter.rawValue): the tap was made HERE, so the answer must be here"
        )
        #expect(notice.failure.bookId == Self.bookId, "the notice must name the book that failed")
        #expect(notice.failure.error.category == .serviceUnavailable)
        #expect(
            notice.identifierPrefix == "category-save-failure",
            "the pushed screen owns its own identifier prefix"
        )
        #expect(
            !pushed.savedBookIds.contains(Self.bookId),
            "the bookmark on this screen must show the value the server actually holds"
        )
    }

    @Test("a session revoked mid-write is surfaced on the pushed screen",
          arguments: Presenter.allCases)
    func revokedSessionReachesThePushedScreen(_ presenter: Presenter) async throws {
        let permit = SessionWorkPermit()
        let repository = repository(writeFails: nil)
        let store = SavedBooksStore(repository: repository, workPermit: permit)
        let screen = screen(presenter, repository: repository, savedBooks: store)
        await screen.model.fetch()
        #expect(screen.model.canToggleSaved)

        permit.invalidate()
        await screen.model.toggleSaved(bookId: Self.bookId)

        let pushed = screen.categoryDetail(Self.category)
        let notice = try #require(
            pushed.saveFailureNotice,
            "\(presenter.rawValue): a refused write must say why the bookmark sprang back"
        )
        #expect(notice.failure.error.category == .authentication)
        #expect(!pushed.savedBookIds.contains(Self.bookId))
        #expect(await repository.toggleCalls == 0, "a denied write must never reach the server")
    }

    // MARK: - Successful write

    @Test("a successful save raises no notice on the pushed screen and keeps the bookmark",
          arguments: Presenter.allCases)
    func successfulSaveRaisesNoNoticeOnThePushedScreen(_ presenter: Presenter) async {
        let repository = repository(writeFails: nil)
        let screen = screen(presenter, repository: repository)
        await screen.model.fetch()

        await screen.model.toggleSaved(bookId: Self.bookId)

        let pushed = screen.categoryDetail(Self.category)
        #expect(
            pushed.saveFailureNotice == nil,
            "\(presenter.rawValue): a write the server took must not raise a notice"
        )
        #expect(pushed.savedBookIds.contains(Self.bookId), "the save must persist on this screen")
        #expect(await repository.toggleCalls == 1)
    }

    // MARK: - Offline write

    @Test("an offline save on the pushed screen gets the offline treatment, not a generic error",
          arguments: Presenter.allCases)
    func offlineSaveGetsTheOfflineTreatment(_ presenter: Presenter) async throws {
        let repository = repository(writeFails: .offline)
        let screen = screen(presenter, repository: repository)
        await screen.model.fetch()

        await screen.model.toggleSaved(bookId: Self.bookId)

        let notice = try #require(screen.categoryDetail(Self.category).saveFailureNotice)
        #expect(
            notice.failure.error.category == .connection,
            "\(presenter.rawValue): an unreachable server is a connection failure, not a fault"
        )
        #expect(notice.failure.error.title == "You're Offline")
        #expect(notice.failure.error.supportCode == .connection)
        // The connection category is what selects the offline indicator over the
        // generic warning triangle, in the identical component the shelves use.
        #expect(
            InlineFailureNotice(
                error: notice.failure.error,
                identifierPrefix: notice.identifierPrefix,
                onRetry: {}
            ).indicatorName == "wifi.slash"
        )
    }

    // MARK: - The retry actually retries

    @Test("the pushed screen's retry re-drives THAT write and clears the notice",
          arguments: Presenter.allCases)
    func retryOnThePushedScreenReDrivesTheWrite(_ presenter: Presenter) async throws {
        let repository = repository(writeFails: .offline)
        let screen = screen(presenter, repository: repository)
        await screen.model.fetch()
        await screen.model.toggleSaved(bookId: Self.bookId)
        let notice = try #require(screen.categoryDetail(Self.category).saveFailureNotice)
        #expect(await repository.toggleCalls == 1)

        let store = try #require(screen.categoryDetail(Self.category).savedBooks)
        await repository.setToggleError(nil)
        notice.onRetry()

        // The model clears the notice when the retried write STARTS, so a
        // cleared notice does not say the write arrived. Wait for the second
        // write to reach the server and for the store to finish with it.
        await waitUntil(timeout: .seconds(20)) {
            await repository.toggleCalls >= 2 && !store.isWriting(Self.bookId)
        }

        #expect(
            await repository.toggleCalls == 2,
            "\(presenter.rawValue): the retry must reach the server again, exactly once"
        )
        #expect(screen.model.saveFailure == nil, "a recovered write leaves no notice behind")
        let pushed = screen.categoryDetail(Self.category)
        #expect(pushed.saveFailureNotice == nil)
        #expect(
            pushed.savedBookIds.contains(Self.bookId),
            "the retry asks for exactly what the first tap asked for"
        )
        #expect(
            store.confirmedValue(Self.bookId) == true,
            "the bookmark must rest on the server's answer, not on the optimistic flip"
        )
    }

    @Test("the pushed screen carries a retry even where the bookmark itself is withdrawn",
          arguments: Presenter.allCases)
    func retryChannelSurvivesAWithdrawnBookmark(_ presenter: Presenter) async {
        let repository = FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: [],
            savedError: .offline
        )
        let screen = screen(presenter, repository: repository)
        await screen.model.fetch()
        #expect(!screen.model.canToggleSaved, "nothing was confirmed, so there is nothing to flip")

        let pushed = screen.categoryDetail(Self.category)
        #expect(
            pushed.onToggleSaved == nil,
            "\(presenter.rawValue): a bookmark that cannot write is not rendered at all"
        )
        #expect(
            pushed.onRetrySave != nil,
            "the notice's retry must never depend on the bookmark being live: copy promising an action the screen cannot run is the same lie in a new place"
        )
    }

    // MARK: - It renders

    @Test("the pushed screen lays out with the notice above the list")
    func noticeRendersOnThePushedScreen() {
        let view = CategoryDetailView(
            category: Self.category,
            books: Fixtures.books,
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences(),
            store: keyValueStore(),
            saveFailure: ShelfSaveFailure(
                bookId: Self.bookId,
                error: UserFacingError(category: .connection)
            ),
            onToggleSaved: { _ in },
            onRetrySave: { _ in }
        )
        #expect(view.saveFailureNotice != nil)
        for scheme in [ColorScheme.light, .dark] {
            for size in [DynamicTypeSize.large, .accessibility5] {
                let label = Comment(rawValue: "\(scheme) / \(size) renders")
                let renderer = ImageRenderer(
                    content: view
                        .frame(width: 393, height: 852)
                        .environment(\.colorScheme, scheme)
                        .environment(\.dynamicTypeSize, size)
                )
                renderer.scale = 2
                #if canImport(AppKit)
                #expect(renderer.nsImage != nil, label)
                #else
                #expect(renderer.uiImage != nil, label)
                #endif
            }
        }
    }
}
