import Models
import CoreKit
@testable import LibraryFeature

/// A ``LibraryRepository`` test double that can fail each lane independently,
/// counts per-lane calls, and can gate the catalog lane so a stale completion
/// can be forced to land after a newer refresh.
///
/// It exists to prove the WP-DISCOVER-01 resilience contract:
/// - per-lane failures are isolated (inject one lane's error, assert siblings
///   still populate);
/// - a stale catalog completion cannot overwrite a newer refresh (gate + release);
/// - per-lane retry reloads ONLY that lane (assert sibling call counters).
public actor FaultInjectingLibraryRepository: LibraryRepository {

    // Data returned on success.
    private var catalogStub: [BookCatalogItem]
    private var progressStub: ProgressOverviewResponse
    private var savedStub: [String]
    private let searchIndexStub: SearchIndexResponse?

    // Per-lane forced errors. When set, that lane throws instead of returning.
    private var catalogError: AppError?
    private var progressError: AppError?
    private var savedError: AppError?
    /// Fails the saved-state WRITE only, so a lane that reads fine can still
    /// have a save rejected — the shape a shelf save failure actually has.
    private var toggleError: AppError?

    // Per-lane call counters — the evidence for per-lane retry isolation.
    public private(set) var catalogCalls = 0
    public private(set) var progressCalls = 0
    public private(set) var savedCalls = 0
    public private(set) var toggleCalls = 0

    // Catalog gate: when armed, the next `getCatalog()` suspends until released.
    private var holdCatalog = false
    private var catalogGate: CheckedContinuation<Void, Never>?
    // Deterministic park signal: set once a `getCatalog()` call has actually
    // suspended on the gate, so a waiter can be woken the instant it parks
    // instead of polling a clock (which races CPU contention under `--parallel`).
    private var catalogParked = false
    private var parkSignal: CheckedContinuation<Void, Never>?

    public init(
        catalog: [BookCatalogItem] = [],
        progress: ProgressOverviewResponse = ProgressOverviewResponse(progress: []),
        savedBookIds: [String] = [],
        catalogError: AppError? = nil,
        progressError: AppError? = nil,
        savedError: AppError? = nil,
        toggleError: AppError? = nil,
        searchIndex: SearchIndexResponse? = nil
    ) {
        self.catalogStub = catalog
        self.progressStub = progress
        self.savedStub = savedBookIds
        self.catalogError = catalogError
        self.progressError = progressError
        self.savedError = savedError
        self.toggleError = toggleError
        self.searchIndexStub = searchIndex
    }

    // MARK: - Fault / data control

    public func setCatalog(_ catalog: [BookCatalogItem]) { catalogStub = catalog }
    public func setCatalogError(_ error: AppError?) { catalogError = error }
    public func setProgressError(_ error: AppError?) { progressError = error }
    public func setSavedError(_ error: AppError?) { savedError = error }
    public func setToggleError(_ error: AppError?) { toggleError = error }

    /// Arms the catalog gate so the NEXT `getCatalog()` suspends until
    /// ``releaseCatalog()`` is called. The return value is captured before the
    /// suspension, so mutating `catalogStub` afterwards affects only later calls.
    public func armCatalogHold() {
        holdCatalog = true
        catalogParked = false
    }

    /// Releases a suspended `getCatalog()` call.
    public func releaseCatalog() {
        holdCatalog = false
        catalogGate?.resume()
        catalogGate = nil
    }

    /// `true` while a `getCatalog()` call is parked on the gate.
    public var isCatalogHeld: Bool { catalogGate != nil }

    /// Suspends until an armed `getCatalog()` call has ACTUALLY parked on the
    /// gate, then returns. This is a deterministic replacement for polling
    /// ``isCatalogHeld`` on a wall-clock loop: the stale-completion test can no
    /// longer flake when CPU contention under `--parallel` starves the poll.
    /// Ordering-safe either way — if the call parks first, this returns at once;
    /// if the waiter arrives first, it is resumed the instant the call parks.
    public func waitForCatalogHold() async {
        if catalogParked { return }
        await withCheckedContinuation { parkSignal = $0 }
    }

    // MARK: - LibraryRepository

    public func getCatalog() async throws -> [BookCatalogItem] {
        catalogCalls += 1
        let result = catalogStub
        let err = catalogError
        if holdCatalog {
            holdCatalog = false
            await withCheckedContinuation { continuation in
                catalogGate = continuation
                // Announce the park to any deterministic waiter.
                catalogParked = true
                parkSignal?.resume()
                parkSignal = nil
            }
        }
        try Task.checkCancellation()
        if let err { throw err }
        return result
    }

    public func getProgressOverview() async throws -> ProgressOverviewResponse {
        progressCalls += 1
        if let progressError { throw progressError }
        return progressStub
    }

    public func getSaved() async throws -> [String] {
        savedCalls += 1
        if let savedError { throw savedError }
        return savedStub
    }

    public func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
        toggleCalls += 1
        if let toggleError { throw toggleError }
        if let savedError { throw savedError }
        if saved {
            if !savedStub.contains(bookId) { savedStub.append(bookId) }
        } else {
            savedStub.removeAll { $0 == bookId }
        }
        return savedStub
    }

    public func getSearchIndex() async throws -> SearchIndexResponse {
        if let stub = searchIndexStub { return stub }
        return SearchIndexResponse(books: catalogStub.map { book in
            SearchIndexBook(
                bookId: book.bookId,
                title: book.title,
                author: book.author,
                categories: book.categories,
                tags: book.tags,
                cover: book.cover,
                chapters: []
            )
        })
    }
}
