import Foundation
import Models
import CoreKit
@testable import LibraryFeature

// MARK: - Fixtures

/// Two disjoint one-book indexes plus a combined one. Disjoint fixtures make a
/// stale-vs-fresh assertion unambiguous: a result set can only have come from
/// one of them.
enum SearchFixtures {

    static let atomicHabits = SearchIndexBook(
        bookId: "b-atomic-habits",
        title: "Atomic Habits",
        author: "James Clear",
        categories: ["Productivity"],
        tags: ["habits"],
        cover: nil,
        chapters: [
            SearchIndexChapter(chapterId: "ch-ah-1", number: 1, title: "The Surprising Power"),
        ]
    )

    static let deepWork = SearchIndexBook(
        bookId: "b-deep-work",
        title: "Deep Work",
        author: "Cal Newport",
        categories: ["Focus"],
        tags: ["focus"],
        cover: nil,
        chapters: [
            SearchIndexChapter(chapterId: "ch-dw-1", number: 1, title: "Deep Work Is Valuable"),
        ]
    )

    /// Both books — the normal, fully populated index.
    static var index: SearchIndexResponse {
        SearchIndexResponse(books: [atomicHabits, deepWork])
    }

    /// An index that can only ever answer "atomic".
    static var atomicOnlyIndex: SearchIndexResponse {
        SearchIndexResponse(books: [atomicHabits])
    }

    /// An index that can only ever answer "deep".
    static var deepOnlyIndex: SearchIndexResponse {
        SearchIndexResponse(books: [deepWork])
    }

    static var catalog: [BookCatalogItem] {
        [
            BookCatalogItem(
                bookId: "b-catalog-only", title: "Catalog Only", author: "Fallback Author",
                categories: ["Reference"], tags: [], cover: nil,
                variantFamily: .emh, status: "published",
                latestVersion: 1, currentPublishedVersion: 1, updatedAt: ""
            ),
        ]
    }
}

// MARK: - Gated repository

/// A ``LibraryRepository`` double for the search surface.
///
/// Two properties matter for this package:
///
/// 1. **The search-index lane can be parked.** ``armHold(_:)`` makes the next
///    N `getSearchIndex()` calls suspend on a continuation until
///    ``releaseAll()``, and ``waitForParks(_:)`` suspends the *test* until they
///    have actually parked. That is what makes "older query lands after a newer
///    one" a deterministic sequence rather than a timing race.
/// 2. **It never fakes the guard under test.** A parked call deliberately does
///    NOT check `Task.isCancelled` before returning, so a stale completion is
///    genuinely delivered to the model. Only the model's own supersede guard
///    can stop it from being published — a double that swallowed the stale
///    result would make the test pass for the wrong reason.
///
/// Every lane is counted, so guest-scope tests can assert that search touches
/// the public catalog surfaces only.
actor GatedSearchRepository: LibraryRepository {

    private var index: SearchIndexResponse
    private var catalog: [BookCatalogItem]
    private var searchIndexError: AppError?
    private var catalogError: AppError?
    /// Mirrors production: when the device is offline and a cache exists, the
    /// live repository RETURNS the cached payload (it does not throw), and
    /// reports that the answer came from an unrevalidated cache.
    private var isOffline = false

    // Per-lane call counters.
    private(set) var searchIndexCalls = 0
    private(set) var catalogCalls = 0
    private(set) var savedCalls = 0
    private(set) var progressCalls = 0
    private(set) var toggleCalls = 0

    /// Number of upcoming `getSearchIndex()` calls that must park.
    private var holdsRemaining = 0
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var parkedTotal = 0
    private var parkWaiters: [(needed: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(
        index: SearchIndexResponse = SearchFixtures.index,
        catalog: [BookCatalogItem] = SearchFixtures.catalog,
        searchIndexError: AppError? = nil,
        catalogError: AppError? = nil,
        isOffline: Bool = false
    ) {
        self.index = index
        self.catalog = catalog
        self.searchIndexError = searchIndexError
        self.catalogError = catalogError
        self.isOffline = isOffline
    }

    // MARK: - Control

    func setIndex(_ index: SearchIndexResponse) { self.index = index }

    /// Takes the device offline *with a warm cache* — the production case the
    /// live repository serves from disk rather than failing.
    func setOffline(_ offline: Bool) { isOffline = offline }

    /// Fails both public lanes with `error` (or clears the override with `nil`).
    func setError(_ error: AppError?) {
        searchIndexError = error
        catalogError = error
    }

    /// Parks the next `count` `getSearchIndex()` calls until ``releaseAll()``.
    func armHold(_ count: Int = 1) { holdsRemaining += count }

    /// Suspends until at least `count` calls have parked on the gate.
    func waitForParks(_ count: Int = 1) async {
        if parkedTotal >= count { return }
        await withCheckedContinuation { continuation in
            parkWaiters.append((needed: count, continuation: continuation))
        }
    }

    /// Resumes every parked call, oldest first.
    func releaseAll() {
        let waiting = parked
        parked = []
        for continuation in waiting { continuation.resume() }
    }

    /// Resumes the most recently parked call only.
    ///
    /// Releasing newest-first is what makes a stale-overwrite test meaningful:
    /// the older call then completes LAST, so a missing supersede guard shows
    /// up as the older answer winning rather than being harmlessly overwritten.
    func releaseNewest() {
        guard let continuation = parked.popLast() else { return }
        continuation.resume()
    }

    /// Resumes the oldest parked call only.
    func releaseOldest() {
        guard !parked.isEmpty else { return }
        let continuation = parked.removeFirst()
        continuation.resume()
    }

    /// Number of `getSearchIndex()` calls that have returned past the gate.
    private(set) var completedSearchIndexCalls = 0

    // MARK: - LibraryRepository

    func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse> {
        LibraryPayload(value: try await getSearchIndex(), origin: origin)
    }

    func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        LibraryPayload(value: try await getCatalog(), origin: origin)
    }

    /// Provenance the live repository would report for the current gate state.
    private var origin: LibraryDataOrigin { isOffline ? .offlineCache : .network }

    func getSearchIndex() async throws -> SearchIndexResponse {
        searchIndexCalls += 1
        // Snapshot the payload BEFORE suspending: a parked call is a call that
        // already read the server's answer, so a later ``setIndex(_:)`` must
        // affect only subsequent calls. Without this, a "stale" completion
        // would silently return fresh data and prove nothing.
        let payload = index
        let error = searchIndexError
        if holdsRemaining > 0 {
            holdsRemaining -= 1
            await withCheckedContinuation { continuation in
                parked.append(continuation)
                parkedTotal += 1
                notifyParkWaiters()
            }
        }
        completedSearchIndexCalls += 1
        if let error { throw error }
        return payload
    }

    func getCatalog() async throws -> [BookCatalogItem] {
        catalogCalls += 1
        if let catalogError { throw catalogError }
        return catalog
    }

    func getProgressOverview() async throws -> ProgressOverviewResponse {
        progressCalls += 1
        return ProgressOverviewResponse(progress: [])
    }

    func getSaved() async throws -> [String] {
        savedCalls += 1
        return []
    }

    func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
        toggleCalls += 1
        return []
    }

    // MARK: - Private

    private func notifyParkWaiters() {
        let satisfied = parkWaiters.filter { parkedTotal >= $0.needed }
        parkWaiters.removeAll { parkedTotal >= $0.needed }
        for waiter in satisfied { waiter.continuation.resume() }
    }
}

// MARK: - Manual clock

/// A `Clock` whose time only moves when the test moves it.
///
/// `sleep(until:)` parks the caller until ``advance(by:)`` (or
/// ``releaseAll()``) pushes logical `now` past its deadline, so a debounce test
/// never sleeps on the wall clock and cannot flake under `--parallel`.
///
/// Deliberately NOT cancellation-aware: a superseded sleeper resumes normally
/// and its task must be stopped by the model's own cancellation/supersede
/// guard. A clock that threw `CancellationError` would hide whether that guard
/// exists at all.
final class ManualClock: Clock, @unchecked Sendable {

    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let lock = NSLock()
    private var _now = Instant(offset: .zero)
    private var sleepers: [(deadline: Instant, continuation: CheckedContinuation<Void, Never>)] = []
    private var sleeperTotal = 0
    private var waiters: [(needed: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var now: Instant { lock.withLock { _now } }
    var minimumResolution: Duration { .zero }

    /// Total number of sleeps that have parked, including released ones.
    var parkedSleepCount: Int { lock.withLock { sleeperTotal } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let alreadyDue = lock.withLock { !(_now < deadline) }
        if alreadyDue { return }
        await withCheckedContinuation { continuation in
            let waitersToNotify: [CheckedContinuation<Void, Never>] = lock.withLock {
                sleepers.append((deadline: deadline, continuation: continuation))
                sleeperTotal += 1
                let satisfied = waiters.filter { sleeperTotal >= $0.needed }
                waiters.removeAll { sleeperTotal >= $0.needed }
                return satisfied.map(\.continuation)
            }
            for waiter in waitersToNotify { waiter.resume() }
        }
    }

    /// Suspends until at least `count` sleeps have parked on this clock.
    func waitForSleepers(_ count: Int = 1) async {
        let ready = lock.withLock { sleeperTotal >= count }
        if ready { return }
        await withCheckedContinuation { continuation in
            var resumeImmediately = false
            lock.withLock {
                if sleeperTotal >= count {
                    resumeImmediately = true
                } else {
                    waiters.append((needed: count, continuation: continuation))
                }
            }
            if resumeImmediately { continuation.resume() }
        }
    }

    /// Moves logical time forward and resumes every sleeper that is now due.
    func advance(by duration: Duration) {
        let due: [CheckedContinuation<Void, Never>] = lock.withLock {
            _now = _now.advanced(by: duration)
            let ready = sleepers.filter { !(_now < $0.deadline) }
            sleepers.removeAll { !(_now < $0.deadline) }
            return ready.map(\.continuation)
        }
        for continuation in due { continuation.resume() }
    }

    /// Resumes every parked sleeper regardless of its deadline. Test teardown
    /// uses this so a superseded task never leaks a suspended continuation.
    func releaseAll() {
        let all: [CheckedContinuation<Void, Never>] = lock.withLock {
            let ready = sleepers.map(\.continuation)
            sleepers = []
            return ready
        }
        for continuation in all { continuation.resume() }
    }
}
