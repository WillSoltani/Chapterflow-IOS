import Foundation
import Observation
import Models
import CoreKit

/// Observable model driving ``DiscoverView``.
///
/// Derives curated shelves (New, Popular, For You, by category) from the catalog
/// in memory so shelf switching is instant without extra network calls.
/// The "For You" shelf is seeded by the user's interest categories injected from
/// outside (onboarding selections, or the categories of their in-progress books).
@Observable
@MainActor
public final class DiscoverModel {

    public typealias LoadState = LibraryLaneState

    // MARK: - Per-lane state (independent fault isolation — WP-DISCOVER-01)

    /// Public catalog lane — drives the whole-screen skeleton / error / empty
    /// treatment. The private saved lane never pulls the catalog down.
    public private(set) var catalogState: LibraryLaneState = .idle
    /// Private saved-books lane. Absent (`.idle`) for guests.
    public private(set) var savedState: LibraryLaneState = .idle

    /// Whole-screen load state, projected from the PUBLIC catalog lane only, so
    /// a failed private (saved) lane can never blank the public shelves.
    public var loadState: LoadState { catalogState }

    // MARK: - State

    public private(set) var books: [BookCatalogItem] = []

    /// The saved-set owner shared with every screen handed the same instance —
    /// at minimum each ``BookDetailView`` pushed from this one. See
    /// ``SavedBooksStore`` for the exact scope of that guarantee.
    public let savedBooksStore: SavedBooksStore

    /// The saved books to display, read from the shared owner.
    public var savedBookIds: Set<String> { savedBooksStore.savedBookIds }

    /// Whether a save control may be rendered at all — `true` only once the
    /// server has confirmed the saved set. Until then there is no value to flip,
    /// so a shelf bookmark would be an unwired control (AGENTS §3); the honest
    /// surface is ``shouldShowSavedError`` with its retry.
    public var canToggleSaved: Bool { savedBooksStore.hasConfirmedSet }

    /// The last save write that did not settle, or `nil` when none has.
    ///
    /// A failed save rolls the bookmark back to server truth; without this the
    /// rollback is all the reader gets — a bookmark that flips, plays a confirm
    /// haptic and springs back is indistinguishable from a bug (AGENTS §3, §15).
    /// The shelf renders it in the same designed treatment Book Detail uses.
    public private(set) var saveFailure: ShelfSaveFailure?

    /// True when the latest refresh failed offline but a prior successful catalog
    /// load is still on screen — drives the quiet offline footnote banner instead
    /// of an error wall (DESIGN_LANGUAGE_SPEC §State treatments). Owned solely by
    /// the public catalog lane so the concurrent saved lane cannot race it.
    public private(set) var isShowingCachedContentOffline = false

    /// True when the reader's last pull-to-refresh could not reach the origin
    /// for a reason other than being offline, while the catalog on screen was
    /// kept. Mirrors ``HomeModel/catalogRefreshFailed``.
    public private(set) var catalogRefreshFailed = false

    /// True when a loaded catalog has no books — the designed empty-state signal.
    public var isContentEmpty: Bool {
        if case .loaded = catalogState { return books.isEmpty }
        return false
    }

    // MARK: - Inline lane-error visibility (fault isolation — CF-040)

    /// Whether the saved lane should surface its inline error row. The saved
    /// lane's data (`savedBookIds`) is reflected in the bookmark state of every
    /// shelf card; when a REFRESH fails but prior saved IDs are retained, the row
    /// would contradict the still-correct bookmarks it sits above — a false-failure
    /// message over valid content (AGENTS §3 truthful states, §15 cache survives a
    /// transient failure). The lane state still RECORDS the error (pull-to-refresh
    /// recovers it); the row appears only when the lane errored with no retained
    /// saved state to contradict.
    public var shouldShowSavedError: Bool {
        savedState.isError && savedBookIds.isEmpty
    }

    /// Categories the user expressed interest in (from onboarding or in-progress books).
    public var userInterests: [String]

    private let repository: any LibraryRepository
    private let isGuest: Bool

    // Per-lane generation tokens — a stale completion cannot overwrite a newer
    // refresh, and a per-lane retry invalidates only its own in-flight load.
    @ObservationIgnored private var catalogGeneration: UInt64 = 0
    @ObservationIgnored private var savedGeneration: UInt64 = 0

    // MARK: - Init

    /// - Parameters:
    ///   - isGuest: when `true`, the private saved lane is absent (not errored) —
    ///     a signed-out Discover renders the public catalog fully (D2-GUEST-SCOPE).
    public init(
        repository: any LibraryRepository,
        userInterests: [String] = [],
        isGuest: Bool = false,
        savedBooks: SavedBooksStore? = nil
    ) {
        self.repository = repository
        self.userInterests = userInterests
        self.isGuest = isGuest
        self.savedBooksStore = savedBooks ?? SavedBooksStore(repository: repository)
    }

    // MARK: - Curated shelves

    /// Books sorted by `updatedAt` descending — the "New & Updated" shelf.
    /// `updatedAt` is optional on the wire (the deployed catalog omits it);
    /// ties (including the all-nil case) break on `bookId` so the shelf order
    /// is STABLE across fetches (Swift's sort is not stability-guaranteed).
    public var newBooks: [BookCatalogItem] {
        books
            .sorted {
                let lhs = $0.updatedAt ?? ""
                let rhs = $1.updatedAt ?? ""
                if lhs != rhs { return lhs > rhs }
                return $0.bookId < $1.bookId
            }
            .prefix(12)
            .map { $0 }
    }

    /// "Popular" — catalog order (server implicitly orders by engagement).
    /// Capped at 12 for the shelf.
    public var popularBooks: [BookCatalogItem] {
        Array(books.prefix(12))
    }

    /// "For You" — books whose categories overlap with the account's stored
    /// interests (`AppPreferences.interestIds`), capped at 12.
    ///
    /// Empty when there are no interests or no book matches them, so the shelf
    /// titled "For You" is not drawn: Popular relabelled as personal would be a
    /// claim about the reader nothing measured (CL-112). Popular has its own shelf.
    public var forYouBooks: [BookCatalogItem] {
        let interestSet = Set(userInterests.map { $0.lowercased() })
        guard !interestSet.isEmpty else { return [] }
        let matched = books.filter { book in
            book.categories.contains { interestSet.contains($0.lowercased()) }
        }
        return Array(matched.prefix(12))
    }

    /// All books grouped by their primary category, sorted alphabetically.
    public var booksByCategory: [(category: String, books: [BookCatalogItem])] {
        var grouped: [String: [BookCatalogItem]] = [:]
        for book in books {
            let cat = book.categories.first ?? "Other"
            grouped[cat, default: []].append(book)
        }
        return grouped
            .map { (category: $0.key, books: $0.value) }
            .sorted { $0.category < $1.category }
    }

    /// Sorted, unique category names for the browse grid.
    public var allCategories: [String] {
        let cats = books.flatMap { $0.categories }
        return Array(Set(cats)).sorted()
    }

    // MARK: - Actions

    /// Fetches the catalog (public) and saved state (private) as independent
    /// lanes: the shelves render even when the saved lane fails, and for guests
    /// the saved lane is skipped entirely (absent, not errored). The catalog
    /// lane is a cache-first read.
    public func fetch() async {
        await load(refreshingCatalog: false)
    }

    /// Pull-to-refresh: as ``fetch()``, but the catalog comes from
    /// ``LibraryRepository/refreshCatalog()`` (the origin, not the cache).
    public func refresh() async {
        await load(refreshingCatalog: true)
    }

    private func load(refreshingCatalog: Bool) async {
        catalogGeneration &+= 1
        let catalogGen = catalogGeneration
        catalogState = .loading
        // A refresh re-reads the very fact the failed write was about, so the
        // old notice would be answering a question this fetch is re-asking.
        saveFailure = nil

        guard !isGuest else {
            savedState = .idle
            savedBooksStore.reset()
            await loadCatalog(generation: catalogGen, refreshing: refreshingCatalog)
            return
        }

        savedGeneration &+= 1
        let savedGen = savedGeneration
        savedState = .loading

        async let catalog: Void = loadCatalog(generation: catalogGen, refreshing: refreshingCatalog)
        async let saved: Void = loadSaved(generation: savedGen)
        _ = await (catalog, saved)
    }

    /// Reloads ONLY the public catalog lane.
    public func retryCatalog() async {
        catalogGeneration &+= 1
        let generation = catalogGeneration
        catalogState = .loading
        await loadCatalog(generation: generation)
    }

    /// Reloads ONLY the private saved lane. No-op for guests.
    public func retrySaved() async {
        guard !isGuest else { return }
        savedGeneration &+= 1
        let generation = savedGeneration
        savedState = .loading
        await loadSaved(generation: generation)
    }

    // MARK: - Lane loaders

    private func loadCatalog(generation: UInt64, refreshing: Bool = false) async {
        do {
            let payload: LibraryPayload<[BookCatalogItem]>
            if refreshing {
                payload = try await repository.refreshCatalog()
            } else {
                payload = try await repository.loadCatalog()
            }
            guard generation == catalogGeneration else { return }
            books = payload.value
            // `.offlineCache` is the offline signal for a cache-first read that
            // succeeded; `.unknown` keeps the pre-provenance behaviour.
            isShowingCachedContentOffline = payload.origin == .offlineCache
            catalogRefreshFailed = false
            catalogState = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard generation == catalogGeneration else { return }
            let appErr = error as? AppError
            if case .offline? = appErr, !books.isEmpty {
                isShowingCachedContentOffline = true
                catalogRefreshFailed = false
                catalogState = .loaded
            } else if refreshing, !books.isEmpty {
                // The origin refused a refresh: keep the last confirmed catalog
                // and say the refresh failed (not offline).
                isShowingCachedContentOffline = false
                catalogRefreshFailed = true
                catalogState = .loaded
            } else {
                isShowingCachedContentOffline = false
                catalogRefreshFailed = false
                catalogState = .error(appErr.map { $0.errorDescription ?? $0.code } ?? error.localizedDescription)
            }
        }
    }

    private func loadSaved(generation: UInt64) async {
        do {
            let saved = try await repository.getSaved()
            guard generation == savedGeneration else { return }
            savedBooksStore.adopt(saved)
            savedState = .loaded
        } catch is CancellationError {
            return
        } catch let appErr as AppError {
            guard generation == savedGeneration else { return }
            if case .offline = appErr, !savedBookIds.isEmpty {
                savedState = .loaded
            } else {
                savedState = .error(appErr.errorDescription ?? appErr.code)
            }
        } catch {
            guard generation == savedGeneration else { return }
            savedState = .error(error.localizedDescription)
        }
    }

    /// Optimistically toggles the saved state for a book through the shared owner.
    ///
    /// Returns how the write settled; `.notLoaded` means the tap had nothing to
    /// flip, which callers prevent by gating the control on ``canToggleSaved``.
    ///
    /// A write that does NOT settle is recorded in ``saveFailure`` before the
    /// outcome is returned. The flip stays optimistic and the rollback still
    /// restores server truth; what changes is that the reader is told why the
    /// bookmark moved back, exactly as Book Detail already tells them.
    @discardableResult
    public func toggleSaved(bookId: String) async -> SavedBooksStore.WriteOutcome {
        saveFailure = nil
        let outcome = await savedBooksStore.toggle(bookId)
        if let error = outcome.userFacingFailure {
            saveFailure = ShelfSaveFailure(bookId: bookId, error: error)
        }
        return outcome
    }

    /// Clears the save-failure notice.
    public func dismissSaveFailure() { saveFailure = nil }
}

// MARK: - Banner inputs

/// What Discover's banners open (CL-112), from the session scope's engagement
/// surfaces — the app shell builds it at Home's call site. `nil` for a guest or
/// without a session: then neither banner is drawn, never an inert one.
public struct DiscoverBanners {
    let onShowJourneys: @MainActor () -> Void
    let activeEvent: @MainActor () -> SeasonalEvent?
    let loadActiveEvent: @MainActor () -> Void
    let onShowEvent: @MainActor (SeasonalEvent) -> Void

    /// - Parameters:
    ///   - onShowJourneys: opens the mounted Journeys list.
    ///   - activeEvent: the event `GET /book/events/active` said is running,
    ///     or `nil` while that is unread, failed or none.
    ///   - loadActiveEvent: asks the server whether an event is running.
    ///   - onShowEvent: opens that event.
    public init(
        onShowJourneys: @escaping @MainActor () -> Void,
        activeEvent: @escaping @MainActor () -> SeasonalEvent?,
        loadActiveEvent: @escaping @MainActor () -> Void,
        onShowEvent: @escaping @MainActor (SeasonalEvent) -> Void
    ) {
        self.onShowJourneys = onShowJourneys
        self.activeEvent = activeEvent
        self.loadActiveEvent = loadActiveEvent
        self.onShowEvent = onShowEvent
    }
}
