import CoreKit
import Fixtures
import Models
import Testing
@testable import LibraryFeature

/// The Book Detail save control: optimistic, rollback-safe, single-flight, and
/// always settling on the server's answer (WP-LIB-DETAIL-01).
@MainActor
@Suite("Book Detail — save toggle (WP-LIB-DETAIL-01)")
struct BookDetailSaveToggleTests {

    private func model(_ repo: any BookDetailRepository) -> BookDetailModel {
        BookDetailModel(bookId: "b-atomic-habits", repository: repo)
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
        async let write: Void = model.toggleSaved()
        await repo.waitForWriteInFlight()

        #expect(model.isSaved == true, "the UI must flip immediately, not after the round trip")
        #expect(model.isSavingSaved)

        await repo.openGate()
        await write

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

    // MARK: - Concurrency

    @Test("a double tap never runs two writes at once and settles on the server truth")
    func doubleTapIsSingleFlight() async {
        let repo = GatedSaveRepository(saved: false)
        let model = model(repo)
        await model.fetch()

        await repo.closeGate()
        async let first: Void = model.toggleSaved()
        await repo.waitForWriteInFlight()

        // Second tap lands while the first write is still in flight.
        await model.toggleSaved()
        #expect(model.isSaved == false, "the second tap flips the display back at once")

        await repo.openGate()
        await first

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

    @Test("a refresh that lands mid-write discards the superseded write result")
    func supersededWriteDoesNotCommit() async {
        let repo = GatedSaveRepository(saved: false)
        let model = model(repo)
        await model.fetch()

        await repo.closeGate()
        async let write: Void = model.toggleSaved()
        await repo.waitForWriteInFlight()

        // A fresh load (e.g. after an account change) re-reads the lane while
        // the write is still in flight.
        await model.fetch()
        await repo.openGate()
        await write

        #expect(model.savedState == .known(false), "a superseded write must not commit")
        #expect(model.isSaved == false)
    }

    // MARK: - Lane independence

    @Test("a repository without saved-books authority shows no save control")
    func unsupportedLaneHidesTheControl() async {
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.inProgressState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
        let model = model(repo)
        await model.fetch()

        #expect(model.savedState == .unsupported)
        #expect(!model.canToggleSaved)
        #expect(model.isSaved == nil)

        await model.toggleSaved()
        #expect(await repo.savedMutationKeys.isEmpty, "an unsupported lane must not write")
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
        let repo = FakeBookDetailRepository(
            manifest: BookDetailModelTests.manifest,
            state: BookDetailModelTests.inProgressState,
            entitlement: BookDetailModelTests.proEntitlement(),
            saved: true,
            savedReadError: .offline
        )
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
    }

    // MARK: - One account-scoped saved truth

    @Test("a save made on Book Detail is reflected by the list behind it")
    func detailSaveReconcilesWithTheListBehindIt() async {
        let backend = SharedSavedBooksBackend()
        let library = LibraryModel(repository: backend)
        let detail = BookDetailModel(bookId: "b-atomic-habits", repository: backend)
        // The seam every list surface wires when it pushes Book Detail.
        detail.onSavedStateChanged = { bookId, saved in
            library.applyConfirmedSavedState(bookId: bookId, saved: saved)
        }

        await library.fetch()
        await detail.fetch()
        #expect(library.savedBookIds.isEmpty)

        await detail.toggleSaved()
        #expect(detail.isSaved == true)

        #expect(
            library.savedBookIds.contains("b-atomic-habits"),
            "the list must not keep showing a book as unsaved after Book Detail saved it"
        )
    }

    @Test("the same save action carries a mutation identity from either screen")
    func bothSaveWritePathsCarryAMutationIdentity() async {
        let backend = SharedSavedBooksBackend()
        let library = LibraryModel(repository: backend)
        let detail = BookDetailModel(bookId: "b-atomic-habits", repository: backend)
        await library.fetch()
        await detail.fetch()

        await detail.toggleSaved()
        await library.toggleSaved(bookId: "b-deep-work")

        let keys = await backend.mutationKeys
        #expect(keys.count == 2)
        #expect(
            keys.allSatisfy { $0?.isEmpty == false },
            "the identical user action must be idempotent from both screens"
        )
    }
}

// MARK: - Test double

/// Non-isolated fixtures so the actor double can build responses off the main actor.
enum SaveFixtures {
    static var manifest: BookManifest { Fixtures.bookManifest }

    static var inProgressState: BookStateGetResponse {
        BookStateGetResponse(
            stateStatus: .started,
            state: Fixtures.bookState.state,
            applicationStates: Fixtures.bookState.applicationStates
        )
    }

    static var proEntitlement: EntitlementResponse {
        EntitlementResponse(
            entitlement: Entitlement(
                plan: .pro, proStatus: "active", proSource: "apple",
                freeBookSlots: 1, unlockedBookIds: [],
                unlockedBooksCount: 0, remainingFreeStarts: 0,
                currentPeriodEnd: nil, cancelAtPeriodEnd: nil,
                licenseKey: nil, licenseExpiresAt: nil
            ),
            paywall: nil
        )
    }
}

/// A saved-lane repository whose write can be held open, so optimistic display,
/// rollback and single-flight behaviour are observable deterministically.
actor GatedSaveRepository: BookDetailRepository {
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

    init(saved: Bool, writeError: AppError? = nil, refusesWrites: Bool = false) {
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

    func getBook(id: String) async throws -> BookManifest {
        SaveFixtures.manifest
    }

    func getBookState(id: String) async throws -> BookStateGetResponse {
        SaveFixtures.inProgressState
    }

    func startBook(id: String) async throws -> BookStateResponse {
        throw AppError.notFound
    }

    func getEntitlements() async throws -> EntitlementResponse {
        SaveFixtures.proEntitlement
    }

    func getSavedState(id: String) async throws -> Bool? {
        readCount += 1
        if let readError { throw readError }
        return saved
    }

    func setSavedState(id: String, saved: Bool, mutationKey: String) async throws -> Bool? {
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
        guard !refusesWrites else { return self.saved }
        self.saved = saved
        return saved
    }
}

/// One account-scoped backend behind BOTH the list surface (`LibraryRepository`)
/// and Book Detail (`BookDetailRepository`), so the two screens can be observed
/// agreeing — or diverging — about the same saved state.
actor SharedSavedBooksBackend: LibraryRepository, BookDetailRepository {
    private var savedBookIds: Set<String>
    /// One entry per write, in order; `nil` records a write that carried no
    /// client mutation identity.
    private(set) var mutationKeys: [String?] = []

    init(savedBookIds: Set<String> = []) {
        self.savedBookIds = savedBookIds
    }

    // MARK: - LibraryRepository

    func getCatalog() async throws -> [BookCatalogItem] { Fixtures.books }

    func getProgressOverview() async throws -> ProgressOverviewResponse {
        Fixtures.progressOverview
    }

    func getSaved() async throws -> [String] { savedBookIds.sorted() }

    func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
        mutationKeys.append(nil)
        apply(bookId: bookId, saved: saved)
        return savedBookIds.sorted()
    }

    func toggleSaved(bookId: String, saved: Bool, mutationKey: String) async throws -> [String] {
        mutationKeys.append(mutationKey)
        apply(bookId: bookId, saved: saved)
        return savedBookIds.sorted()
    }

    func getSearchIndex() async throws -> SearchIndexResponse {
        throw AppError.notFound
    }

    // MARK: - BookDetailRepository

    func getBook(id: String) async throws -> BookManifest { SaveFixtures.manifest }

    func getBookState(id: String) async throws -> BookStateGetResponse {
        SaveFixtures.inProgressState
    }

    func startBook(id: String) async throws -> BookStateResponse {
        throw AppError.notFound
    }

    func getEntitlements() async throws -> EntitlementResponse { SaveFixtures.proEntitlement }

    func getSavedState(id: String) async throws -> Bool? { savedBookIds.contains(id) }

    func setSavedState(id: String, saved: Bool, mutationKey: String) async throws -> Bool? {
        mutationKeys.append(mutationKey)
        apply(bookId: id, saved: saved)
        return savedBookIds.contains(id)
    }

    private func apply(bookId: String, saved: Bool) {
        if saved { savedBookIds.insert(bookId) } else { savedBookIds.remove(bookId) }
    }
}
