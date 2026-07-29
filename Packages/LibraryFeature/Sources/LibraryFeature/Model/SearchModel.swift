import Foundation
import Observation
import Models
import CoreKit
import Persistence

/// Observable model driving ``GlobalSearchView``.
///
/// Search is **public-catalog only**: it reads the search index (and the
/// catalog as a degraded fallback) and never touches an account-scoped
/// surface, so a signed-out visitor gets the same honest result set as a
/// member without a single private-lane call.
///
/// Three invariants shape the design (WP-SEARCH-01 / CF2-029):
///
/// - **Single flight.** Every asynchronous search runs in the shared
///   ``TaskSlot``, so a new keystroke cancels the previous search instead of
///   racing it. Generation tokens back the slot up: a completion that arrives
///   after a newer request was issued is dropped, never published.
/// - **Testable time.** The keystroke debounce sleeps on an injected `Clock`,
///   so tests advance logical time instead of the wall clock.
/// - **Nothing usable is erased.** A transient refresh failure keeps the last
///   good index and its results on screen and reports the issue alongside them
///   (AGENTS §15); an error wall appears only when there is nothing to show.
/// - **Cached is labelled as cached.** Freshness comes from the repository's
///   reported provenance (``LibraryDataOrigin``), not from whether a call threw
///   — a cache-first repository answers an offline read *successfully*, so an
///   error-derived offline state would only ever appear for a user with no
///   cache, i.e. with nothing to show it over (AGENTS §13).
@Observable
@MainActor
public final class SearchModel {

    // MARK: - Nested types

    public enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    public struct BookResult: Identifiable {
        public let book: SearchIndexBook
        public var id: String { book.bookId }
    }

    public struct ChapterResult: Identifiable {
        public let book: SearchIndexBook
        public let chapter: SearchIndexChapter
        public var id: String { chapter.chapterId }
    }

    // MARK: - State

    public private(set) var loadState: LoadState = .idle
    public private(set) var bookResults: [BookResult] = []
    public private(set) var chapterResults: [ChapterResult] = []
    public private(set) var recentSearches: [String] = []
    public private(set) var suggestedCategories: [String] = []

    /// The trimmed query the currently published results belong to; empty when
    /// no results are published. A superseded query can never leave its value
    /// here, so the UI can echo the query its results actually answer.
    public private(set) var committedQuery: String = ""

    /// `true` while an asynchronous search (debounce or index load) is in
    /// flight. Drives the loading treatment and suppresses a premature
    /// "no results" verdict.
    public private(set) var isSearchInFlight = false

    /// `true` when what is on screen came from a local cache that could not be
    /// revalidated — the quiet offline banner, never a wall.
    ///
    /// Two paths reach it, and both are production paths:
    /// - the repository *succeeded* off an unrevalidated cache while the device
    ///   had no network path (``LibraryDataOrigin/offlineCache``);
    /// - a refresh *failed* for connectivity reasons while usable results were
    ///   already on screen.
    ///
    /// The first is the ordinary offline case and cannot be inferred from a
    /// thrown error, because a cache-first repository does not throw when it
    /// has a cache to serve.
    public private(set) var isShowingCachedResultsOffline = false

    /// `true` while a user-initiated retry is running.
    ///
    /// The retry control reflects this (progress + disabled) so the tap is
    /// never a no-op-looking control, and concurrent taps coalesce onto the
    /// same load instead of each issuing another index fetch (AGENTS §14,
    /// "Loading controls prevent duplicates").
    public private(set) var isRetrying = false

    /// Privacy-safe, actionable issue for the current surface; `nil` when
    /// healthy. Retains no raw error, backend message, URL, or identifier.
    public private(set) var searchIssue: UserFacingError?

    /// `true` once an index (or its catalog fallback) has loaded, i.e. there is
    /// something to search against.
    public private(set) var isIndexReady = false

    private var indexBooks: [SearchIndexBook] = []

    // MARK: - Query

    public var rawQuery: String = ""

    /// True while the user has typed something to search for.
    public var isSearching: Bool {
        !rawQuery.trimmingCharacters(in: .whitespaces).isEmpty
    }

    public var hasResults: Bool {
        !bookResults.isEmpty || !chapterResults.isEmpty
    }

    /// True when a settled search for the current query found nothing — the
    /// designed empty state. False while a search is still running, so the
    /// empty state never flashes over an in-flight query.
    public var isShowingNoResults: Bool {
        isSearching && !isSearchInFlight && !hasResults && isIndexReady
    }

    // MARK: - Dependencies

    private let repository: any LibraryRepository
    private let kvStore: KeyValueStore
    private let clock: any Clock<Duration>
    private let debounceInterval: Duration

    /// Single in-flight search. Starting a new one cancels the previous.
    @ObservationIgnored private let searchSlot = TaskSlot()
    /// Bumped by every new search request; a completion whose token no longer
    /// matches is stale and must not publish.
    @ObservationIgnored private var searchGeneration: UInt64 = 0
    /// The same guard for index loads, which have their own entry point.
    @ObservationIgnored private var indexGeneration: UInt64 = 0

    private static let recentKey = "search.recentQueries.v1"
    private static let maxRecent = 10

    // MARK: - Init

    /// - Parameters:
    ///   - debounceInterval: keystroke coalescing window; `.zero` disables it.
    ///   - clock: time source for the debounce. Tests inject a manual clock so
    ///     no real time passes (WP-NET-02 seam).
    public init(
        repository: any LibraryRepository,
        kvStore: KeyValueStore = KeyValueStore(),
        debounceInterval: Duration = .milliseconds(300),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.repository = repository
        self.kvStore = kvStore
        self.debounceInterval = debounceInterval
        self.clock = clock
        loadRecentSearches()
    }

    // MARK: - Data loading

    /// Loads the public search index, falling back to the public catalog when
    /// the index is unavailable. Concurrent calls supersede rather than drop:
    /// the newest load always wins, whatever order the answers arrive in.
    public func fetch() async {
        indexGeneration &+= 1
        let generation = indexGeneration
        if !isIndexReady { loadState = .loading }
        await loadIndex(generation: generation)
    }

    /// Reloads the index and re-runs the SAME query, so retrying after a
    /// failure never costs the user their context.
    ///
    /// Single-flight: while a retry is running further taps coalesce onto it
    /// rather than each spawning another index load. `isRetrying` is published
    /// throughout, so the control shows progress and disables itself — a retry
    /// that changes nothing observable is indistinguishable from a dead control
    /// (AGENTS §3, §14).
    public func retry() async {
        guard !isRetrying else { return }
        isRetrying = true
        defer { isRetrying = false }

        searchSlot.cancel()
        searchGeneration &+= 1
        isSearchInFlight = false
        await fetch()
    }

    /// Cancels in-flight search work and invalidates every pending completion.
    ///
    /// Called when the search surface goes away or the active account changes:
    /// work started under the previous scope can no longer publish into the
    /// next one, even when its answer is already on the way back.
    public func cancelInFlightWork() {
        searchSlot.cancel()
        searchGeneration &+= 1
        indexGeneration &+= 1
        isSearchInFlight = false
    }

    private func loadIndex(generation: UInt64) async {
        do {
            let payload = try await repository.loadSearchIndex()
            guard generation == indexGeneration else { return }
            commitIndex(payload.value.books, origin: payload.origin)
        } catch is CancellationError {
            return
        } catch {
            // Index unavailable: the public catalog still supports book-level
            // search (without chapter titles) — degraded, not blank.
            do {
                let payload = try await repository.loadCatalog()
                guard generation == indexGeneration else { return }
                commitIndex(payload.value.map(Self.indexBook(from:)), origin: payload.origin)
            } catch is CancellationError {
                return
            } catch let fallbackError {
                guard generation == indexGeneration else { return }
                applyLoadFailure(fallbackError)
            }
        }
    }

    /// Publishes a successfully loaded index, labelled by where it came from.
    ///
    /// A load that succeeds off an unrevalidated cache while the device is
    /// offline keeps the offline banner up: the results are usable but they are
    /// not current, and AGENTS §13 forbids presenting them as synchronized.
    ///
    /// ``LibraryDataOrigin/unknown`` (a repository that does not track
    /// provenance, including a forwarding wrapper that did not override the
    /// provenance methods) clears the banner rather than guessing: claiming
    /// "offline, cached" without evidence is as dishonest as hiding it. Such a
    /// caller still gets the refresh-failure path in ``applyLoadFailure(_:)``.
    private func commitIndex(_ books: [SearchIndexBook], origin: LibraryDataOrigin) {
        indexBooks = books
        isIndexReady = true
        isShowingCachedResultsOffline = origin == .offlineCache
        searchIssue = nil
        loadState = .loaded
        updateSuggestedCategories()
        publishResults(for: rawQuery)
    }

    /// Applies a load failure without destroying anything usable.
    private func applyLoadFailure(_ error: any Error) {
        let issue = UserFacingError.mapping(error) ?? UserFacingError(category: .serviceUnavailable)
        searchIssue = issue

        // AGENTS §15: valid cached content is never erased by a transient
        // failure. With a usable index in hand the results stay on screen and
        // the issue is reported beside them; the error wall is reserved for
        // the case where there is genuinely nothing to show.
        guard isIndexReady else {
            isShowingCachedResultsOffline = false
            loadState = .error(issue.message)
            return
        }
        isShowingCachedResultsOffline = issue.category == .connection
        loadState = .loaded
    }

    private static func indexBook(from book: BookCatalogItem) -> SearchIndexBook {
        SearchIndexBook(
            bookId: book.bookId,
            title: book.title,
            author: book.author,
            categories: book.categories,
            tags: book.tags,
            cover: book.cover,
            chapters: []
        )
    }

    // MARK: - Query handling (called from the view via onChange)

    /// Called by the view whenever `rawQuery` changes. Coalesces keystrokes on
    /// the injected clock and runs in the single-flight slot.
    public func onQueryChanged() {
        scheduleSearch(rawQuery, debounced: true)
    }

    /// Applies `query` immediately, bypassing the debounce (tapping a recent
    /// search or a suggested topic is an explicit, already-settled intent).
    public func applyQueryNow(_ query: String) {
        rawQuery = query
        scheduleSearch(query, debounced: false)
    }

    private func scheduleSearch(_ query: String, debounced: Bool) {
        // Any earlier search is superseded the moment a new one is requested,
        // including one still waiting out its debounce.
        searchSlot.cancel()
        searchGeneration &+= 1

        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            isSearchInFlight = false
            publishResults(for: query)
            return
        }

        // Already showing exactly these results (the view re-reports the query
        // that `applyQueryNow` just set): nothing to run, and running it anyway
        // would flash a loading treatment over settled results.
        if debounced && isIndexReady && trimmed == committedQuery {
            isSearchInFlight = false
            return
        }

        // Fast path: with the index resident, filtering is pure and
        // synchronous — no task to race, nothing to wait for.
        if !debounced && isIndexReady {
            isSearchInFlight = false
            publishResults(for: query)
            return
        }

        startSearchTask(query, debounced: debounced)
    }

    private func startSearchTask(_ query: String, debounced: Bool) {
        let generation = searchGeneration
        isSearchInFlight = true
        if !isIndexReady { loadState = .loading }

        searchSlot.start { [weak self] in
            guard let self else { return }
            if debounced {
                do {
                    try await self.clock.sleep(for: self.debounceInterval)
                } catch {
                    return // superseded during the debounce window
                }
            }
            await self.runSearch(query, generation: generation)
        }
    }

    private func runSearch(_ query: String, generation: UInt64) async {
        guard !Task.isCancelled, generation == searchGeneration else { return }

        if !isIndexReady {
            indexGeneration &+= 1
            await loadIndex(generation: indexGeneration)
        }

        // Re-check AFTER the await: a newer query may have been requested while
        // this one was loading, and it owns the surface now.
        guard !Task.isCancelled, generation == searchGeneration else { return }
        isSearchInFlight = false
        publishResults(for: query)
    }

    // MARK: - Private filtering

    private func publishResults(for query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            bookResults = []
            chapterResults = []
            committedQuery = ""
            return
        }
        let lowQ = trimmed.lowercased()
        let books = indexBooks.filter { book in
            book.title.lowercased().contains(lowQ) ||
            book.author.lowercased().contains(lowQ) ||
            book.categories.contains { $0.lowercased().contains(lowQ) } ||
            book.tags.contains { $0.lowercased().contains(lowQ) }
        }
        bookResults = books.map { BookResult(book: $0) }

        let bookMatchIds = Set(books.map { $0.bookId })
        chapterResults = indexBooks.flatMap { book in
            book.chapters
                .filter { $0.title.lowercased().contains(lowQ) }
                .filter { _ in !bookMatchIds.contains(book.bookId) }
                .map { ChapterResult(book: book, chapter: $0) }
        }
        committedQuery = trimmed
    }

    private func updateSuggestedCategories() {
        var freq: [String: Int] = [:]
        for book in indexBooks {
            for cat in book.categories { freq[cat, default: 0] += 1 }
        }
        suggestedCategories = freq
            .sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .prefix(8)
            .map { $0.key }
    }

    // MARK: - Recent searches

    /// Commits `query` to the persisted recent-searches list.
    public func commitSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var recent = recentSearches
        recent.removeAll { $0.lowercased() == trimmed.lowercased() }
        recent.insert(trimmed, at: 0)
        if recent.count > Self.maxRecent {
            recent = Array(recent.prefix(Self.maxRecent))
        }
        recentSearches = recent
        saveRecentSearches()
    }

    public func removeRecentSearch(_ query: String) {
        recentSearches.removeAll { $0 == query }
        saveRecentSearches()
    }

    public func clearRecentSearches() {
        recentSearches = []
        saveRecentSearches()
    }

    private func loadRecentSearches() {
        recentSearches = kvStore.value([String].self, forKey: Self.recentKey) ?? []
    }

    private func saveRecentSearches() {
        try? kvStore.set(recentSearches, forKey: Self.recentKey)
    }
}
