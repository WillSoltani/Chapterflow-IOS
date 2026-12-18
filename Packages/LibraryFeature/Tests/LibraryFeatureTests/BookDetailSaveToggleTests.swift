import CoreKit
import Fixtures
import Models
import Testing
@testable import LibraryFeature

/// The Book Detail save control: optimistic, rollback-safe, single-flight, always
/// settling on the server's answer — and reading/writing the SAME saved-books
/// owner the shelves use, never a second copy of that fact (WP-LIB-DETAIL-01).
@MainActor
@Suite("Book Detail — save toggle (WP-LIB-DETAIL-01)")
struct BookDetailSaveToggleTests {

    static let bookId = "b-atomic-habits"

    private static func detailRepository() -> FakeBookDetailRepository {
        FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.inProgressState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
    }

    private func model(
        _ repo: GatedSaveRepository,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) -> BookDetailModel {
        BookDetailModel(
            bookId: Self.bookId,
            repository: Self.detailRepository(),
            savedBooks: SavedBooksStore(repository: repo, workPermit: workPermit)
        )
    }

    // MARK: - Optimism and confirmation

    @Test("the control flips on tap, before the server answers, then settles on the server value")
    func flipsBeforeTheServerAnswers() async {
        let repo = GatedSaveRepository(saved: false)
        let model = model(repo)
        await model.fetch()

        #expect(model.canToggleSaved)
        #expect(model.isSaved == false)

        await repo.closeGate()
        async let write: SavedBooksStore.WriteOutcome = model.toggleSaved()
        await repo.waitForWriteInFlight()

        #expect(model.isSaved == true, "the UI must flip immediately, not after the round trip")
        #expect(model.isSavingSaved)

        await repo.openGate()
        _ = await write

        #expect(model.isSaved == true)
        #expect(model.savedState == .known(true))
        #expect(model.saveError == nil)
        #expect(await repo.writeLog == [true])
    }

    @Test("a failed write rolls back and surfaces the failure")
    func failedWriteRollsBack() async {
        let repo = GatedSaveRepository(saved: false, writeError: .offline)
        let model = model(repo)
        await model.fetch()

        await model.toggleSaved()

        #expect(model.isSaved == false, "a failed save must not leave a phantom bookmark")
        #expect(model.savedState == .known(false))
        #expect(model.saveError?.category == .connection)
        #expect(model.saveError?.recovery == .retry)
        #expect(!model.isSavingSaved)
    }

    @Test("a retry after a failed write clears the error and commits")
    func retryAfterFailureCommits() async {
        let repo = GatedSaveRepository(saved: false, writeError: .offline)
        let model = model(repo)
        await model.fetch()
        await model.toggleSaved()
        #expect(model.saveError != nil)

        await repo.clearWriteError()
        await model.toggleSaved()

        #expect(model.saveError == nil)
        #expect(model.isSaved == true)
    }

    @Test("a session-permit denial is reported, never a silent snap-back")
    func sessionDenialIsSurfaced() async {
        // The account session is revoked (sign-out / account switch) before the
        // write can begin. The bookmark rolls back — but a bookmark that springs
        // back with no explanation is indistinguishable from a bug.
        let permit = SessionWorkPermit()
        let repo = GatedSaveRepository(saved: false)
        let model = model(repo, workPermit: permit)
        await model.fetch()
        #expect(model.isSaved == false)

        permit.invalidate()
        await model.toggleSaved()

        #expect(model.isSaved == false, "a refused write must not leave a phantom bookmark")
        #expect(model.saveError != nil, "the denial must be surfaced, not swallowed")
        #expect(model.saveError?.category == .authentication)
        #expect(await repo.writeLog.isEmpty, "a denied write must never reach the server")
    }

    // MARK: - Concurrency

    @Test("a double tap never runs two writes at once and settles on the server truth")
    func doubleTapIsSingleFlight() async {
        let repo = GatedSaveRepository(saved: false)
        let model = model(repo)
        await model.fetch()

        await repo.closeGate()
        async let first: SavedBooksStore.WriteOutcome = model.toggleSaved()
        await repo.waitForWriteInFlight()

        // Second tap lands while the first write is still in flight.
        await model.toggleSaved()
        #expect(model.isSaved == false, "the second tap flips the display back at once")

        await repo.openGate()
        _ = await first

        #expect(await repo.maxConcurrentWrites == 1, "two writes must never overlap")
        #expect(await repo.writeLog == [true, false])
        #expect(model.isSaved == false, "the toggle settles on the server's last answer")
        #expect(model.savedState == .known(false))
    }

    @Test("a server answer that contradicts the request wins without a write storm")
    func contradictingServerAnswerWins() async {
        let repo = GatedSaveRepository(saved: false, refusesWrites: true)
        let model = model(repo)
        await model.fetch()

        await model.toggleSaved()

        #expect(model.isSaved == false, "the server's answer is the truth, not the request")
        #expect(model.savedState == .known(false))
        #expect(await repo.writeLog.count == 1, "a refused write must not be retried in a loop")
    }

    @Test("every write carries a distinct client mutation key")
    func writesCarryMutationKeys() async {
        let repo = GatedSaveRepository(saved: false)
        let model = model(repo)
        await model.fetch()

        await model.toggleSaved()
        await model.toggleSaved()

        let keys = await repo.mutationKeys
        #expect(keys.count == 2)
        #expect(!keys.contains(""))
        #expect(Set(keys).count == 2)
    }

    @Test("a refresh landing mid-write discards the stale result and re-drives the tap")
    func supersededWriteIsRedrivenNotDropped() async {
        let repo = GatedSaveRepository(saved: false)
        let model = model(repo)
        await model.fetch()

        await repo.closeGate()
        async let write: SavedBooksStore.WriteOutcome = model.toggleSaved()
        await repo.waitForWriteInFlight()

        // A fresh load (e.g. returning to the screen) re-reads the lane while the
        // write is still in flight, and reads the pre-write value.
        await model.fetch()
        await repo.openGate()
        _ = await write

        // Two writes prove the first answer was DISCARDED: had the superseded
        // result committed, the confirmed value would already match the tap and
        // no second write would have been issued.
        #expect(
            await repo.writeLog == [true, true],
            "the superseded write result must not commit, and the tap must not be dropped"
        )
        #expect(model.savedState == .known(true), "the user's tap still settles on the server")
        #expect(model.isSaved == true)
        #expect(model.saveError == nil)
    }

    // MARK: - Lane independence

    @Test("a composition with no saved-books owner shows no save control")
    func unsupportedLaneHidesTheControl() async {
        let model = BookDetailModel(
            bookId: Self.bookId,
            repository: Self.detailRepository(),
            savedBooks: nil
        )
        await model.fetch()

        #expect(model.savedState == .unsupported)
        #expect(!model.canToggleSaved)
        #expect(model.isSaved == nil)

        await model.toggleSaved()
        #expect(!model.isSavingSaved, "an unsupported lane must not write")
    }

    @Test("a guest never reaches the private saved lane")
    func guestHasNoSavedLane() async {
        let repo = GatedSaveRepository(saved: true)
        let model = model(repo)
        model.isGuest = true
        await model.fetch()

        #expect(model.savedState == .unsupported)
        #expect(!model.canToggleSaved)
        #expect(await repo.readCount == 0)
    }

    @Test("a failing saved lane never blanks metadata, progress or entitlement")
    func savedLaneFailureIsIsolated() async {
        let repo = GatedSaveRepository(saved: true)
        await repo.failReads(with: .offline)
        let model = model(repo)
        await model.fetch()

        #expect(model.manifest != nil)
        #expect(model.primaryAction == .continueReading)
        #expect(model.entitlement?.plan == .pro)
        #expect(model.savedState == .unavailable)
        #expect(!model.canToggleSaved, "an unknown saved state must not be rendered as 'not saved'")
    }

    // MARK: - Cached saved state (AGENTS §15)

    @Test("a transient saved-lane refresh failure keeps the confirmed bookmark")
    func savedRefreshFailureKeepsConfirmedValue() async {
        let repo = GatedSaveRepository(saved: true)
        let model = model(repo)
        await model.fetch()
        #expect(model.isSaved == true)

        await repo.failReads(with: .offline)
        await model.fetch()

        #expect(
            model.isSaved == true,
            "a confirmed saved value must survive a transient refresh failure"
        )
        #expect(
            model.canToggleSaved,
            "the save control must not vanish because a refresh failed"
        )
        #expect(model.savedRefreshError?.category == .connection)
    }

}

// MARK: - Test double

/// A saved-books ``LibraryRepository`` whose write can be held open, so
/// optimistic display, rollback and single-flight behaviour are observable
/// deterministically. This is the SAME lane the shelves read — Book Detail has
/// no saved-books transport of its own.
actor GatedSaveRepository: LibraryRepository {
    private var saved: Bool
    private var writeError: AppError?
    private var readError: AppError?
    /// Models a server that refuses the requested value and answers with its own.
    private let refusesWrites: Bool
    private var gateOpen = true
    private var inFlight = 0
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    private(set) var writeLog: [Bool] = []
    private(set) var mutationKeys: [String] = []
    private(set) var maxConcurrentWrites = 0
    private(set) var readCount = 0

    /// The one book this double tracks.
    private let savedBookId: String

    init(
        saved: Bool,
        bookId: String = "b-atomic-habits",
        writeError: AppError? = nil,
        refusesWrites: Bool = false
    ) {
        self.savedBookId = bookId
        self.saved = saved
        self.writeError = writeError
        self.refusesWrites = refusesWrites
    }

    func closeGate() { gateOpen = false }

    func openGate() {
        gateOpen = true
        let waiters = gateWaiters
        gateWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func clearWriteError() { writeError = nil }

    /// Makes every subsequent saved-state read fail (or clears the override),
    /// so a refresh over a confirmed value can be exercised.
    func failReads(with error: AppError?) { readError = error }

    /// Suspends until a write has registered itself as in flight.
    func waitForWriteInFlight() async {
        guard inFlight == 0 else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    // MARK: - LibraryRepository

    func getCatalog() async throws -> [BookCatalogItem] { [] }

    func getProgressOverview() async throws -> ProgressOverviewResponse {
        ProgressOverviewResponse(progress: [])
    }

    func getSearchIndex() async throws -> SearchIndexResponse {
        SearchIndexResponse(books: [])
    }

    func getSaved() async throws -> [String] {
        readCount += 1
        if let readError { throw readError }
        return saved ? [savedBookId] : []
    }

    func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
        try await toggleSaved(bookId: bookId, saved: saved, mutationKey: "")
    }

    func toggleSaved(bookId: String, saved: Bool, mutationKey: String) async throws -> [String] {
        writeLog.append(saved)
        mutationKeys.append(mutationKey)
        inFlight += 1
        maxConcurrentWrites = max(maxConcurrentWrites, inFlight)
        let waiters = startWaiters
        startWaiters = []
        for waiter in waiters { waiter.resume() }
        defer { inFlight -= 1 }

        if !gateOpen {
            await withCheckedContinuation { gateWaiters.append($0) }
        }
        if let writeError { throw writeError }
        if !refusesWrites { self.saved = saved }
        return self.saved ? [bookId] : []
    }
}
