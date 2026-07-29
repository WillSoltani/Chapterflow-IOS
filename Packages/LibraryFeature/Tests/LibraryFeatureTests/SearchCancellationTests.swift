import Testing
import Foundation
import Models
import CoreKit
import Persistence
@testable import LibraryFeature

/// Cancellation, supersede and designed-state contract for global search
/// (WP-SEARCH-01 / CF2-029).
///
/// Ordering here comes from continuations (``GatedSearchRepository``) and time
/// from logical ticks (``ManualClock``) — never from a wall-clock sleep — so
/// the suite is deterministic under `swift test --parallel`. The only waits are
/// condition-based drains of already-released work.
@Suite("Search — cancellation & designed states")
@MainActor
struct SearchCancellationTests {

    private static func store() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
    }

    /// Drains already-released work: waits for a *condition*, never for a
    /// duration. The budget is deliberately generous because the whole package
    /// suite shares one main actor under `--parallel` — a starved executor must
    /// not read as a product failure, and a satisfied condition returns at once.
    private static func drain(_ condition: @escaping () async -> Bool) async {
        await waitUntil(timeout: .seconds(20), condition)
    }

    private static func model(
        repository: any LibraryRepository,
        debounce: Duration = .zero,
        clock: any Clock<Duration> = ManualClock()
    ) -> SearchModel {
        SearchModel(
            repository: repository,
            kvStore: store(),
            debounceInterval: debounce,
            clock: clock
        )
    }

    // MARK: - Supersede / cancellation

    @Test("a superseded index load cannot overwrite the newer one")
    func supersededIndexLoadCannotCommit() async {
        let repo = GatedSearchRepository(index: SearchFixtures.atomicOnlyIndex)
        let model = Self.model(repository: repo)

        // Load #1 parks holding the OLD index.
        await repo.armHold()
        let stale = Task { await model.fetch() }
        await repo.waitForParks()

        // A newer load is issued against fresher data and must be honoured.
        await repo.setIndex(SearchFixtures.deepOnlyIndex)
        await model.fetch()

        // The older load now completes. It must not be able to publish.
        await repo.releaseAll()
        await stale.value

        model.applyQueryNow("deep")
        #expect(
            model.bookResults.map(\.book.bookId) == ["b-deep-work"],
            "the newer index must win; a superseded load must not publish its result"
        )
    }

    @Test("a parked query cannot publish after a newer query has landed")
    func parkedQueryCannotPublishAfterNewerQuery() async {
        let repo = GatedSearchRepository(index: SearchFixtures.index)
        let model = Self.model(repository: repo)
        await repo.armHold(2)

        // Query A ("atomic") starts, must load the index, and parks there.
        model.rawQuery = "atomic"
        model.onQueryChanged()
        await repo.waitForParks(1)

        // Query B ("deep") supersedes it and parks behind it.
        model.rawQuery = "deep"
        model.onQueryChanged()
        await repo.waitForParks(2)

        // B completes first and owns the surface.
        await repo.releaseNewest()
        await Self.drain { model.committedQuery == "deep" }
        #expect(model.bookResults.map(\.book.bookId) == ["b-deep-work"])

        // A now completes LAST. A missing supersede guard would let the older
        // query's results overwrite the newer ones here.
        await repo.releaseOldest()
        await Self.drain { await repo.completedSearchIndexCalls == 2 }
        await Task.yield()

        #expect(model.committedQuery == "deep")
        #expect(
            model.bookResults.map(\.book.bookId) == ["b-deep-work"],
            "results must be query B's and only B's"
        )
        #expect(!model.isSearchInFlight)
    }

    @Test("rapid keystrokes coalesce on the injected clock into one search")
    func rapidKeystrokesCoalesceOnInjectedClock() async {
        let repo = GatedSearchRepository()
        let clock = ManualClock()
        let model = Self.model(repository: repo, debounce: .milliseconds(300), clock: clock)

        model.rawQuery = "a"
        model.onQueryChanged()
        model.rawQuery = "at"
        model.onQueryChanged()
        model.rawQuery = "atomic"
        model.onQueryChanged()

        // Nothing may publish before the debounce window elapses, and the
        // window is logical: no real time has passed.
        #expect(model.committedQuery == "")
        // All three keystroke tasks must be parked on the clock before logical
        // time moves, otherwise a late one would park past the new `now` and
        // wait for a tick that never comes.
        await clock.waitForSleepers(3)
        #expect(await repo.searchIndexCalls == 0)

        clock.advance(by: .milliseconds(300))
        await Self.drain { model.committedQuery == "atomic" }

        #expect(model.bookResults.map(\.book.bookId) == ["b-atomic-habits"])
        #expect(
            await repo.searchIndexCalls == 1,
            "superseded keystrokes must not each fetch the index"
        )
        clock.releaseAll()
    }

    @Test("leaving search stops parked work from publishing into the next scope")
    func teardownPreventsCrossScopePublish() async {
        let repo = GatedSearchRepository(index: SearchFixtures.atomicOnlyIndex)
        let model = Self.model(repository: repo)

        await repo.armHold()
        model.rawQuery = "atomic"
        model.onQueryChanged()
        await repo.waitForParks()

        // Account A signs out / the surface is dismissed while work is in
        // flight. The answer is already on its way back.
        model.cancelInFlightWork()
        await repo.releaseAll()
        await Self.drain { await repo.completedSearchIndexCalls == 1 }
        await Task.yield()

        #expect(model.bookResults.isEmpty, "work from the previous scope must not publish")
        #expect(model.committedQuery == "")
        #expect(!model.isSearchInFlight)
    }

    // MARK: - Transient failure / offline / auth

    @Test("a transient refresh failure keeps usable results on screen")
    func transientFailureKeepsResults() async {
        let repo = GatedSearchRepository()
        let model = Self.model(repository: repo)
        await model.fetch()
        model.applyQueryNow("deep")
        #expect(model.bookResults.count == 1)

        await repo.setError(.offline)
        await model.fetch()

        #expect(
            model.bookResults.map(\.book.bookId) == ["b-deep-work"],
            "a transient refresh failure must not erase valid cached results"
        )
        if case .error(let message) = model.loadState {
            Issue.record(
                "offline refresh replaced usable cached results with an error wall: \(message)"
            )
        }
        #expect(model.isShowingCachedResultsOffline, "cached results must be labelled offline")
        #expect(model.searchIssue?.category == .connection)
    }

    @Test("an offline device served from cache says so instead of looking fresh")
    func offlineCacheIsLabelledNotPresentedAsFresh() async {
        // Production shape (LiveLibraryRepository): offline + a warm disk cache
        // returns the cached payload SUCCESSFULLY. Nothing throws, so offline
        // can never be inferred from an error here.
        let repo = GatedSearchRepository(isOffline: true)
        let model = Self.model(repository: repo)

        await model.fetch()
        model.applyQueryNow("deep")

        #expect(model.bookResults.map(\.book.bookId) == ["b-deep-work"])
        #expect(
            model.isShowingCachedResultsOffline,
            "cached results served while offline must be labelled, not presented as current"
        )
        #expect(model.loadState == .loaded)
    }

    @Test("reconnecting clears the offline label on the next successful load")
    func reconnectingClearsTheOfflineLabel() async {
        let repo = GatedSearchRepository(isOffline: true)
        let model = Self.model(repository: repo)
        await model.fetch()
        #expect(model.isShowingCachedResultsOffline)

        await repo.setOffline(false)
        await model.fetch()

        #expect(!model.isShowingCachedResultsOffline)
        #expect(model.searchIssue == nil)
    }

    @Test("the catalog fallback also labels an offline cache")
    func catalogFallbackLabelsOfflineCache() async {
        let repo = GatedSearchRepository(searchIndexError: .notFound, isOffline: true)
        let model = Self.model(repository: repo)

        await model.fetch()
        model.applyQueryNow("Catalog")

        #expect(model.bookResults.map(\.book.bookId) == ["b-catalog-only"])
        #expect(model.isShowingCachedResultsOffline)
    }

    // MARK: - Retry

    @Test("repeated retry taps coalesce onto one index load")
    func repeatedRetryTapsCoalesce() async {
        let repo = GatedSearchRepository()
        let model = Self.model(repository: repo)
        await model.fetch() // load #1
        #expect(await repo.searchIndexCalls == 1)

        // The first tap parks inside the repository, so the next two taps land
        // while it is genuinely still in flight.
        await repo.armHold()
        let first = Task { await model.retry() }
        await repo.waitForParks()
        #expect(model.isRetrying, "an in-flight retry must be observable to the control")

        let second = Task { await model.retry() }
        let third = Task { await model.retry() }
        await second.value
        await third.value

        #expect(
            await repo.searchIndexCalls == 2,
            "duplicate retry taps must coalesce, not each issue another index load"
        )

        await repo.releaseAll()
        await first.value
        #expect(!model.isRetrying)
        #expect(model.loadState == .loaded)
    }

    @Test("a retry that fails again still ends its in-flight state")
    func failedRetryClearsInFlightState() async {
        let repo = GatedSearchRepository(searchIndexError: .offline, catalogError: .offline)
        let model = Self.model(repository: repo)
        await model.fetch()

        await model.retry()

        #expect(!model.isRetrying)
        #expect(model.searchIssue?.category == .connection)
    }

    @Test("an expired session keeps results and reports an actionable issue")
    func authExpiryKeepsResultsAndReportsIssue() async {
        let repo = GatedSearchRepository()
        let model = Self.model(repository: repo)
        await model.fetch()
        model.applyQueryNow("deep")

        await repo.setError(.unauthenticated)
        await model.fetch()

        #expect(model.bookResults.map(\.book.bookId) == ["b-deep-work"])
        #expect(model.searchIssue?.category == .authentication)
        #expect(!model.isShowingCachedResultsOffline, "an auth failure is not an offline banner")
        #expect(model.loadState == .loaded)
    }

    @Test("failure copy is closed UserFacingError text, never raw backend detail")
    func failureCopyIsPrivacySafe() async {
        let repo = GatedSearchRepository(
            searchIndexError: .server(
                code: "INTERNAL", message: "user 42 quota exceeded", requestId: "req-abc"
            ),
            catalogError: .server(
                code: "INTERNAL", message: "user 42 quota exceeded", requestId: "req-abc"
            )
        )
        let model = Self.model(repository: repo)
        await model.fetch()

        guard case .error(let message) = model.loadState else {
            Issue.record("Expected an error state, got \(model.loadState)")
            return
        }
        #expect(!message.contains("user 42"))
        #expect(!message.contains("INTERNAL"))
        #expect(message == model.searchIssue?.message)
    }

    @Test("an unreachable first load shows an error state; retry re-runs the same query")
    func errorStateRetryReRunsSameQuery() async {
        let repo = GatedSearchRepository(searchIndexError: .offline, catalogError: .offline)
        let model = Self.model(repository: repo)

        model.rawQuery = "deep"
        model.onQueryChanged()
        await Self.drain {
            if case .error = model.loadState { return true }
            return false
        }
        #expect(model.searchIssue?.category == .connection)
        #expect(!model.isIndexReady)

        await repo.setError(nil)
        await model.retry()

        #expect(model.loadState == .loaded)
        #expect(model.committedQuery == "deep", "retry must re-run the SAME query")
        #expect(model.bookResults.map(\.book.bookId) == ["b-deep-work"])
        #expect(model.searchIssue == nil)
    }

    // MARK: - Empty / guest scope

    @Test("a settled query with no matches echoes that query in the empty state")
    func noResultsEchoesTheQuery() async {
        let repo = GatedSearchRepository()
        let model = Self.model(repository: repo)
        await model.fetch()

        model.applyQueryNow("zzz-no-such-book")

        #expect(!model.hasResults)
        #expect(model.isShowingNoResults)
        #expect(model.committedQuery == "zzz-no-such-book")
    }

    @Test("signed-out search reads public catalog surfaces only")
    func guestSearchNeverCallsPrivateLanes() async {
        let repo = GatedSearchRepository()
        let model = Self.model(repository: repo)

        await model.fetch()
        model.applyQueryNow("deep")
        model.applyQueryNow("")
        model.rawQuery = "atomic"
        model.onQueryChanged()
        await Self.drain { model.committedQuery == "atomic" }
        await model.retry()

        #expect(model.bookResults.map(\.book.bookId) == ["b-atomic-habits"])
        #expect(await repo.savedCalls == 0, "search must not read the private saved lane")
        #expect(await repo.progressCalls == 0, "search must not read private progress")
        #expect(await repo.toggleCalls == 0)
    }

    @Test("the catalog fallback keeps search usable when the index is unavailable")
    func catalogFallbackKeepsSearchUsable() async {
        let repo = GatedSearchRepository(searchIndexError: .notFound)
        let model = Self.model(repository: repo)

        await model.fetch()
        model.applyQueryNow("Catalog")

        #expect(model.loadState == .loaded)
        #expect(model.bookResults.map(\.book.bookId) == ["b-catalog-only"])
        #expect(await repo.catalogCalls == 1)
    }
}
