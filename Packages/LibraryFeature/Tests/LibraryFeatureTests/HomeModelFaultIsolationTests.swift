import Testing
@testable import LibraryFeature
import Fixtures
import Models
import CoreKit

// MARK: - WP-DISCOVER-01 — section-level fault isolation (CF-040)

/// The resilience contract underneath the WP-DS-02 design conversion:
/// the public catalog (guest-visible shelves) and the private lanes
/// (continue-reading / progress, saved) load INDEPENDENTLY. A private-lane
/// outage must never blank the public catalog, must never erase cached content,
/// and must not leak its error into a sibling lane. Per-lane retry reloads only
/// its own lane, and a stale lane completion cannot overwrite a newer refresh.
@Suite("HomeModel — section fault isolation (WP-DISCOVER-01)")
@MainActor
struct HomeModelFaultIsolationTests {

    private static func healthyRepo(
        catalogError: AppError? = nil,
        progressError: AppError? = nil,
        savedError: AppError? = nil
    ) -> FaultInjectingLibraryRepository {
        FaultInjectingLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: Fixtures.savedBookIds,
            catalogError: catalogError,
            progressError: progressError,
            savedError: savedError
        )
    }

    // MARK: Red proof / FR-1 — a private-lane failure never blanks the catalog

    /// RED at base `22da44d27`: `fetch()` awaited all three lanes under a single
    /// `try`, so a private-lane (progress) failure collapsed the whole load into
    /// `.error` and discarded the already-fetched public catalog.
    @Test("a private (progress) failure never blanks the public catalog")
    func progressFailureKeepsPublicCatalog() async {
        let repo = Self.healthyRepo(
            progressError: .server(code: "boom", message: "progress down", requestId: nil)
        )
        let model = HomeModel(repository: repo)
        await model.fetch()

        // Public catalog renders (populated / error+retry states, EC-1).
        #expect(!model.books.isEmpty)
        #expect(!model.booksByCategory.isEmpty)
        #expect(model.catalogState == .loaded)
        // Whole-screen state is projected from the public lane, never the private.
        if case .error = model.loadState {
            Issue.record("private-lane failure leaked into the whole-screen error state")
        }
        // The failed lane owns its own error; the healthy sibling stayed clean.
        #expect(model.progressState.isError)
        #expect(model.savedState == .loaded)
    }

    /// The mirror case: a saved-lane (private) failure keeps catalog + progress.
    @Test("a private (saved) failure keeps catalog and progress populated")
    func savedFailureKeepsSiblings() async {
        let repo = Self.healthyRepo(savedError: .forbidden)
        let model = HomeModel(repository: repo)
        await model.fetch()

        #expect(!model.books.isEmpty)
        #expect(!model.continueReadingBooks.isEmpty)
        #expect(model.catalogState == .loaded)
        #expect(model.progressState == .loaded)
        #expect(model.savedState.isError)
    }

    /// The inverse isolation: a PUBLIC catalog failure surfaces the whole-screen
    /// error but does not fabricate private-lane data.
    @Test("a public catalog failure shows the screen error without private lanes")
    func catalogFailureShowsScreenError() async {
        let repo = Self.healthyRepo(catalogError: .server(code: "down", message: "catalog down", requestId: nil))
        let model = HomeModel(repository: repo)
        await model.fetch()

        #expect(model.books.isEmpty)
        #expect(model.catalogState.isError)
        if case .error = model.loadState {} else {
            Issue.record("a public catalog failure must surface the whole-screen error state")
        }
    }

    // MARK: FR-2 / EC-4 — cached content is never erased by a transient failure

    @Test("a transient private failure retains previously loaded progress")
    func transientFailureRetainsCachedProgress() async {
        let repo = Self.healthyRepo()
        let model = HomeModel(repository: repo)
        await model.fetch()
        #expect(!model.continueReadingBooks.isEmpty)
        let cachedCount = model.progressItems.count

        // A later offline refresh must not wipe the cached progress lane.
        await repo.setProgressError(.offline)
        await model.retryProgress()

        #expect(model.progressItems.count == cachedCount)
        #expect(!model.continueReadingBooks.isEmpty)
        // Offline WITH cache retains rather than erroring (quiet degrade).
        #expect(model.progressState == .loaded)
    }

    /// A NON-offline transient failure (server 500 / timeout) on a REFRESH that
    /// already has cached content must not render the inline error row over the
    /// still-visible cards — that would be a false-failure message contradicting
    /// valid content (AGENTS §3 truthful states, §15 cache survives). Regression
    /// guard for the row that keyed purely on `…State.isError` while the cache was
    /// retained. The lane still RECORDS the error (pull-to-refresh recovers it);
    /// only the contradicting row is suppressed.
    @Test("a non-offline refresh failure keeps cached lane rows quiet")
    func nonOfflineRefreshFailureKeepsRowsQuiet() async {
        let repo = Self.healthyRepo()
        let model = HomeModel(repository: repo)
        await model.fetch()
        #expect(!model.continueReadingBooks.isEmpty)
        #expect(!model.savedBooks.isEmpty)
        let cachedProgress = model.progressItems.count
        let cachedSaved = model.savedBookIds

        // Server (non-offline) refresh failures on both private lanes.
        await repo.setProgressError(.server(code: "boom", message: "progress down", requestId: nil))
        await repo.setSavedError(.server(code: "boom", message: "saved down", requestId: nil))
        await model.retryProgress()
        await model.retrySaved()

        // Cache retained — never erased by the transient failure.
        #expect(model.progressItems.count == cachedProgress)
        #expect(model.savedBookIds == cachedSaved)
        #expect(!model.continueReadingBooks.isEmpty)
        #expect(!model.savedBooks.isEmpty)
        // The lanes RECORD the failure (retryable)…
        #expect(model.progressState.isError)
        #expect(model.savedState.isError)
        // …but the inline error rows stay QUIET over the visible cached content.
        #expect(!model.shouldShowProgressError)
        #expect(!model.shouldShowSavedError)
    }

    /// The complement: a private-lane failure with NO cached content to fall back
    /// on DOES surface its inline row (first load over an empty cache).
    @Test("a private-lane failure with an empty cache surfaces the inline row")
    func emptyCacheFailureSurfacesRow() async {
        let repo = Self.healthyRepo(
            progressError: .server(code: "x", message: "down", requestId: nil),
            savedError: .server(code: "x", message: "down", requestId: nil)
        )
        let model = HomeModel(repository: repo)
        await model.fetch()

        #expect(model.continueReadingBooks.isEmpty)
        #expect(model.savedBooks.isEmpty)
        #expect(model.shouldShowProgressError)
        #expect(model.shouldShowSavedError)
    }

    // MARK: Guest scope (D2-GUEST-SCOPE) — private lanes absent, not erroring

    @Test("guest Home renders the public catalog and has no private lanes")
    func guestHasNoPrivateLanes() async {
        // Even if the private lanes WOULD fail, a guest must never touch them.
        let repo = Self.healthyRepo(progressError: .unauthenticated, savedError: .unauthenticated)
        let model = HomeModel(repository: repo, isGuest: true)
        await model.fetch()

        #expect(!model.books.isEmpty)
        #expect(model.catalogState == .loaded)
        // Absent (idle), never errored.
        #expect(model.progressState == .idle)
        #expect(model.savedState == .idle)
        #expect(model.progressItems.isEmpty)
        #expect(model.savedBookIds.isEmpty)
        // The private lanes were never requested.
        let progressCalls = await repo.progressCalls
        let savedCalls = await repo.savedCalls
        #expect(progressCalls == 0)
        #expect(savedCalls == 0)
    }

    // MARK: EC-2 — stale completion cannot overwrite a newer refresh

    @Test("a stale catalog completion cannot overwrite a newer refresh")
    func staleCompletionDoesNotOverwrite() async {
        let v1 = Fixtures.books
        let v2 = Array(Fixtures.books.prefix(1)) // deliberately different result
        let repo = FaultInjectingLibraryRepository(
            catalog: v1,
            progress: Fixtures.progressOverview,
            savedBookIds: Fixtures.savedBookIds
        )
        let model = HomeModel(repository: repo)

        // Fetch #1: gate its catalog so it parks mid-flight with the v1 result
        // already captured.
        await repo.armCatalogHold()
        let fetch1 = Task { await model.fetch() }
        await repo.waitForCatalogHold()

        // Fetch #2 supersedes it and completes with v2.
        await repo.setCatalog(v2)
        await model.fetch()
        #expect(model.books.count == v2.count)

        // Now release the parked (stale) fetch #1 — it must NOT overwrite v2.
        await repo.releaseCatalog()
        await fetch1.value

        #expect(model.books.count == v2.count)
        #expect(model.catalogState == .loaded)
    }

    // MARK: FR-1 (retry) — a lane-level retry reloads ONLY that lane

    @Test("retrying the progress lane does not re-request sibling lanes")
    func retryProgressLeavesSiblingsUntouched() async {
        let repo = Self.healthyRepo(progressError: .server(code: "x", message: "down", requestId: nil))
        let model = HomeModel(repository: repo)
        await model.fetch()
        #expect(model.progressState.isError)

        let catalogBefore = await repo.catalogCalls
        let savedBefore = await repo.savedCalls
        let progressBefore = await repo.progressCalls

        // The lane recovers on retry; only its own counter advances.
        await repo.setProgressError(nil)
        await model.retryProgress()

        let catalogAfter = await repo.catalogCalls
        let savedAfter = await repo.savedCalls
        let progressAfter = await repo.progressCalls

        #expect(catalogAfter == catalogBefore)   // public lane untouched
        #expect(savedAfter == savedBefore)        // sibling private lane untouched
        #expect(progressAfter == progressBefore + 1)
        #expect(model.progressState == .loaded)
    }

    @Test("retrying the saved lane reloads only saved")
    func retrySavedOnlyReloadsSaved() async {
        let repo = Self.healthyRepo(savedError: .forbidden)
        let model = HomeModel(repository: repo)
        await model.fetch()
        #expect(model.savedState.isError)

        let catalogBefore = await repo.catalogCalls
        let progressBefore = await repo.progressCalls

        await repo.setSavedError(nil)
        await model.retrySaved()

        let catalogAfter = await repo.catalogCalls
        let progressAfter = await repo.progressCalls
        #expect(catalogAfter == catalogBefore)
        #expect(progressAfter == progressBefore)
        #expect(model.savedState == .loaded)
    }

    // MARK: EC-3 — account A → sign out → B: a guest reload drops A's private data

    @Test("a signed-out reload clears any prior private data")
    func signOutClearsPrivateData() async {
        // Account A loads with progress + saved populated…
        let repo = Self.healthyRepo()
        let model = HomeModel(repository: repo, isGuest: false)
        await model.fetch()
        #expect(!model.savedBookIds.isEmpty)
        #expect(!model.progressItems.isEmpty)

        // …then a guest model (sign-out) must not expose A's private lanes.
        let guestModel = HomeModel(repository: repo, isGuest: true)
        await guestModel.fetch()
        #expect(guestModel.savedBookIds.isEmpty)
        #expect(guestModel.progressItems.isEmpty)
        #expect(!guestModel.books.isEmpty)
    }
}
