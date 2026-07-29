import CoreKit
import Fixtures
import Models
import Persistence
import SwiftUI
import Testing
@testable import LibraryFeature

/// A shelf save must tell the truth when it fails (WP-LIB-DETAIL-01).
///
/// Home, Library and Discover each fired a confirm haptic on the tap and then
/// threw away the `WriteOutcome` the store deliberately returns. On a failed
/// write — offline, revoked session, server error — the bookmark flipped, the
/// haptic said "saved", the bookmark silently snapped back, and nothing on
/// screen explained why. Book Detail has always surfaced it; these tests hold
/// the three shelves to the same standard, in the same designed treatment
/// (AGENTS §3 truthful states, §14 "success follows real success", §15 saved
/// state rolls back and reconciles truthfully).
@MainActor
@Suite("Shelves — a failed save is surfaced, not swallowed")
struct ShelfSaveFailureTests {

    static let bookId = "b-atomic-habits"

    /// The three shelves under test. Each owns its own model type but must reach
    /// the identical conclusion, so every scenario runs against all three.
    enum Shelf: String, CaseIterable, Sendable {
        case home, library, discover
    }

    /// One screen's saved-write surface, so a scenario can be stated once and
    /// asserted for every shelf.
    @MainActor
    protocol SaveFailureSubject {
        var saveFailure: ShelfSaveFailure? { get }
        var savedBookIds: Set<String> { get }
        var canToggleSaved: Bool { get }
        func fetch() async
        @discardableResult
        func toggleSaved(bookId: String) async -> SavedBooksStore.WriteOutcome
    }

    private func subject(
        _ shelf: Shelf,
        repository: FaultInjectingLibraryRepository
    ) -> any SaveFailureSubject {
        switch shelf {
        case .home: return HomeModel(repository: repository)
        case .library: return LibraryModel(repository: repository)
        case .discover: return DiscoverModel(repository: repository)
        }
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

    // MARK: - Failed write

    @Test(
        "a failed save surfaces the designed error and leaves the server's value",
        arguments: Shelf.allCases
    )
    func failedSaveIsSurfaced(_ shelf: Shelf) async {
        let repository = repository(writeFails: .server(code: "boom", message: "boom", requestId: nil))
        let model = subject(shelf, repository: repository)
        await model.fetch()

        #expect(model.canToggleSaved, "the saved lane read fine, so the bookmark is live")
        #expect(!model.savedBookIds.contains(Self.bookId))

        let outcome = await model.toggleSaved(bookId: Self.bookId)

        #expect(outcome == .failed(UserFacingError(category: .serviceUnavailable)))
        #expect(
            model.saveFailure?.error.category == .serviceUnavailable,
            "\(shelf.rawValue): a failed write must reach the reader, not vanish"
        )
        #expect(
            model.saveFailure?.bookId == Self.bookId,
            "the notice must name the book whose save failed, so the retry re-drives THAT write"
        )
        #expect(
            !model.savedBookIds.contains(Self.bookId),
            "the bookmark must roll back to the value the server actually holds"
        )
    }

    @Test("a revoked session mid-write is surfaced, never a silent snap-back",
          arguments: Shelf.allCases)
    func revokedSessionIsSurfaced(_ shelf: Shelf) async {
        let permit = SessionWorkPermit()
        let repository = repository(writeFails: nil)
        let store = SavedBooksStore(repository: repository, workPermit: permit)
        let model: any SaveFailureSubject
        switch shelf {
        case .home: model = HomeModel(repository: repository, savedBooks: store)
        case .library: model = LibraryModel(repository: repository, savedBooks: store)
        case .discover: model = DiscoverModel(repository: repository, savedBooks: store)
        }
        await model.fetch()
        #expect(model.canToggleSaved)

        permit.invalidate()
        let outcome = await model.toggleSaved(bookId: Self.bookId)

        #expect(outcome == .sessionUnavailable)
        #expect(
            model.saveFailure?.error.category == .authentication,
            "\(shelf.rawValue): a refused write must say why the bookmark sprang back"
        )
        #expect(!model.savedBookIds.contains(Self.bookId))
        #expect(await repository.toggleCalls == 0, "a denied write must never reach the server")
    }

    // MARK: - Successful write

    @Test("a successful save raises no error and keeps the bookmark",
          arguments: Shelf.allCases)
    func successfulSaveRaisesNoError(_ shelf: Shelf) async {
        let repository = repository(writeFails: nil)
        let model = subject(shelf, repository: repository)
        await model.fetch()

        let outcome = await model.toggleSaved(bookId: Self.bookId)

        #expect(outcome == .confirmed(true))
        #expect(
            model.saveFailure == nil,
            "\(shelf.rawValue): a write the server took must not raise a notice"
        )
        #expect(model.savedBookIds.contains(Self.bookId), "the save must persist")
        #expect(await repository.toggleCalls == 1)
    }

    @Test("a retry after a failed save clears the notice and commits",
          arguments: Shelf.allCases)
    func retryAfterFailureClearsTheNotice(_ shelf: Shelf) async {
        let repository = repository(writeFails: .offline)
        let model = subject(shelf, repository: repository)
        await model.fetch()
        await model.toggleSaved(bookId: Self.bookId)
        #expect(model.saveFailure != nil)

        await repository.setToggleError(nil)
        await model.toggleSaved(bookId: Self.bookId)

        #expect(model.saveFailure == nil, "\(shelf.rawValue): a recovered write clears its notice")
        #expect(model.savedBookIds.contains(Self.bookId))
    }

    // MARK: - Offline write

    @Test("an offline save gets the offline treatment, not a generic error",
          arguments: Shelf.allCases)
    func offlineSaveGetsTheOfflineTreatment(_ shelf: Shelf) async {
        let repository = repository(writeFails: .offline)
        let model = subject(shelf, repository: repository)
        await model.fetch()

        await model.toggleSaved(bookId: Self.bookId)

        let failure = try? #require(model.saveFailure)
        #expect(
            failure?.error.category == .connection,
            "\(shelf.rawValue): an unreachable server is a connection failure, not a server fault"
        )
        // The connection category is the app's offline copy AND, in the notice,
        // its offline indicator — never the generic warning triangle.
        #expect(failure?.error.title == "You're Offline")
        #expect(failure?.error.supportCode == .connection)
        let notice = InlineFailureNotice(
            error: UserFacingError(category: .connection),
            identifierPrefix: "test",
            onRetry: {}
        )
        #expect(notice.indicatorName == "wifi.slash")
    }

    // MARK: - Optimism is preserved

    @Test("the bookmark still flips before the server answers, then rolls back on failure")
    func optimisticFlipSurvivesTheFix() async {
        let repository = GatedSaveRepository(saved: false, writeError: .offline)
        let model = HomeModel(repository: repository)
        await model.fetch()
        #expect(model.canToggleSaved)

        await repository.closeGate()
        async let write = model.toggleSaved(bookId: Self.bookId)
        await repository.waitForWriteInFlight()

        #expect(
            model.savedBookIds.contains(Self.bookId),
            "the flip must still be optimistic — this fix is about the failure, not the optimism"
        )
        #expect(model.saveFailure == nil, "nothing has failed yet")

        await repository.openGate()
        _ = await write

        #expect(!model.savedBookIds.contains(Self.bookId), "the rollback restores server truth")
        #expect(model.saveFailure?.error.category == .connection)
    }

    // MARK: - A refresh retires the notice

    @Test("a refresh clears a stale save notice", arguments: Shelf.allCases)
    func refreshClearsTheNotice(_ shelf: Shelf) async {
        let repository = repository(writeFails: .offline)
        let model = subject(shelf, repository: repository)
        await model.fetch()
        await model.toggleSaved(bookId: Self.bookId)
        #expect(model.saveFailure != nil)

        await repository.setToggleError(nil)
        await model.fetch()

        #expect(model.saveFailure == nil, "\(shelf.rawValue): the refresh re-asked the question")
    }
}

// MARK: - Conformances

extension HomeModel: ShelfSaveFailureTests.SaveFailureSubject {}
extension LibraryModel: ShelfSaveFailureTests.SaveFailureSubject {}
extension DiscoverModel: ShelfSaveFailureTests.SaveFailureSubject {}

/// The write outcome drives two user-visible answers — the notice and the
/// confirm haptic — so both mappings are pinned here rather than re-derived
/// (differently) in four call sites.
@MainActor
@Suite("Saved write outcome — what the reader is told")
struct SaveWriteOutcomePresentationTests {

    @Test("only a genuine failure produces a notice")
    func failureMapping() {
        let offline = UserFacingError(category: .connection)
        #expect(SavedBooksStore.WriteOutcome.confirmed(true).userFacingFailure == nil)
        #expect(SavedBooksStore.WriteOutcome.confirmed(false).userFacingFailure == nil)
        #expect(SavedBooksStore.WriteOutcome.failed(offline).userFacingFailure == offline)
        #expect(
            SavedBooksStore.WriteOutcome.sessionUnavailable.userFacingFailure?.category
                == .authentication
        )
        // Benign, or the caller's own bug to prevent — never shown as a failure.
        #expect(SavedBooksStore.WriteOutcome.cancelled.userFacingFailure == nil)
        #expect(SavedBooksStore.WriteOutcome.coalesced.userFacingFailure == nil)
        #expect(SavedBooksStore.WriteOutcome.notLoaded.userFacingFailure == nil)
    }

    @Test("the confirm haptic plays only for a write the server took")
    func hapticMapping() {
        #expect(SavedBooksStore.WriteOutcome.confirmed(true).playsSaveConfirmationHaptic)
        #expect(SavedBooksStore.WriteOutcome.confirmed(false).playsSaveConfirmationHaptic)
        #expect(
            !SavedBooksStore.WriteOutcome
                .failed(UserFacingError(category: .connection)).playsSaveConfirmationHaptic,
            "a haptic on a failed write claims a success that never happened"
        )
        #expect(!SavedBooksStore.WriteOutcome.sessionUnavailable.playsSaveConfirmationHaptic)
        #expect(!SavedBooksStore.WriteOutcome.notLoaded.playsSaveConfirmationHaptic)
        #expect(!SavedBooksStore.WriteOutcome.coalesced.playsSaveConfirmationHaptic)
        #expect(!SavedBooksStore.WriteOutcome.cancelled.playsSaveConfirmationHaptic)
    }

    @Test("the notice distinguishes offline from every other failure")
    func indicatorMapping() {
        func notice(_ category: UserFacingError.Category) -> InlineFailureNotice {
            InlineFailureNotice(
                error: UserFacingError(category: category),
                identifierPrefix: "test",
                onRetry: {}
            )
        }
        #expect(notice(.connection).indicatorName == "wifi.slash")
        #expect(notice(.serviceUnavailable).indicatorName == "exclamationmark.triangle.fill")
        #expect(notice(.authentication).indicatorName == "exclamationmark.triangle.fill")
        // Copy and control agree: a recoverable failure offers the retry.
        #expect(notice(.connection).resolvedActionTitle == "Try Again")
        #expect(
            InlineFailureNotice(
                error: UserFacingError(category: .contentUnavailable, recovery: .none),
                identifierPrefix: "test",
                onRetry: {}
            ).resolvedActionTitle == nil,
            "copy never promises an action the notice does not render"
        )
    }

    @Test("the shelf save notice renders in both treatments")
    func noticeRenders() {
        for category in [UserFacingError.Category.connection, .serviceUnavailable] {
            let view = ShelfSaveFailureNotice(
                failure: ShelfSaveFailure(
                    bookId: "b-atomic-habits",
                    error: UserFacingError(category: category)
                ),
                identifierPrefix: "test-save-failure"
            ) {}
                .frame(width: 393)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            #if canImport(AppKit)
            #expect(renderer.nsImage != nil, "\(category) notice renders")
            #else
            #expect(renderer.uiImage != nil, "\(category) notice renders")
            #endif
        }
    }
}
