import Foundation
import Observation
import Models
import CoreKit

/// Observable model driving ``LibraryView``.
///
/// Maintains the full book catalog and saved-state, with client-side
/// search (title / author / tags) and category / saved-only filters.
///
/// The public catalog and the private saved set load as INDEPENDENT lanes
/// (WP-DISCOVER-01, CF-040), exactly as ``HomeModel`` and ``DiscoverModel`` do:
/// a saved-lane failure surfaces on its own lane and never blanks the cached
/// catalog or the bookmarks already confirmed on it (AGENTS §15 — valid cached
/// content is not erased by a transient failure; independent sections degrade
/// independently).
@Observable
@MainActor
public final class LibraryModel {

    public typealias LoadState = LibraryLaneState

    // MARK: - Per-lane state (independent fault isolation)

    /// Public catalog lane — drives the whole-screen skeleton / error treatment.
    /// The private saved lane never pulls it down.
    public private(set) var catalogState: LibraryLaneState = .idle
    /// Private saved-books lane. Absent (`.idle`) for guests.
    public private(set) var savedState: LibraryLaneState = .idle

    /// Whole-screen load state, projected from the PUBLIC catalog lane only, so
    /// a failed saved lane can never blank the catalog the reader can still use.
    public var loadState: LoadState { catalogState }

    // MARK: - State

    public private(set) var allBooks: [BookCatalogItem] = []

    /// The saved-set owner shared with every screen handed the same instance —
    /// at minimum each ``BookDetailView`` pushed from this one, so a save made
    /// there is reflected here without a refresh. See ``SavedBooksStore`` for
    /// the exact scope of that guarantee.
    public let savedBooksStore: SavedBooksStore

    /// The saved books to display, read from the shared owner.
    public var savedBookIds: Set<String> { savedBooksStore.savedBookIds }

    /// Whether a save control may be rendered at all — `true` only once the
    /// server has confirmed the saved set. Until then a bookmark would be a
    /// control with nothing to flip (AGENTS §3).
    public var canToggleSaved: Bool { savedBooksStore.hasConfirmedSet }

    /// The last save write that did not settle, or `nil` when none has.
    ///
    /// A failed save rolls the bookmark back to server truth; without this the
    /// rollback is all the reader gets — a bookmark that flips, plays a confirm
    /// haptic and springs back is indistinguishable from a bug (AGENTS §3, §15).
    /// The shelf renders it in the same designed treatment Book Detail uses.
    public private(set) var saveFailure: ShelfSaveFailure?

    /// Whether the "Saved" filter chip may be offered at all.
    ///
    /// The filter is a claim about the account ("these are your saved books"),
    /// and an unconfirmed saved set is UNKNOWN, not empty. Offering the chip
    /// then produces the one answer the app cannot honestly give — an empty
    /// saved shelf for an account whose saved books it has not read (AGENTS §3,
    /// §15). While the set is unknown the chip is withdrawn and the saved lane's
    /// own error + retry row (``shouldShowSavedError``) is the honest surface.
    public var canFilterBySaved: Bool { savedBooksStore.hasConfirmedSet }

    /// Whether the saved-only filter is actually being applied. `showSavedOnly`
    /// is the user's intent; this is the intent AND a set to apply it to, so a
    /// selection that outlives its confirmed set (an account change, a sign-out)
    /// degrades to the unfiltered catalog rather than to a false empty state.
    public var isSavedFilterActive: Bool { showSavedOnly && canFilterBySaved }

    /// Whether the saved lane should surface its inline error + retry row.
    ///
    /// Mirrors ``HomeModel/shouldShowSavedError`` and
    /// ``DiscoverModel/shouldShowSavedError``: the lane's data is reflected in
    /// the bookmark on every card, so a refresh that failed over still-correct
    /// bookmarks stays quiet rather than contradicting them, while a lane with
    /// nothing to show says so and offers the retry. The lane state still
    /// RECORDS the error either way, so pull-to-refresh recovers it.
    public var shouldShowSavedError: Bool {
        savedState.isError && savedBookIds.isEmpty
    }

    /// True when the last refresh could not reach the server but content from a
    /// prior successful load — the cached catalog and every bookmark on it — is
    /// still on screen. Drives the quiet offline banner instead of an error wall
    /// (DESIGN_LANGUAGE_SPEC §State treatments; AGENTS §15). Either lane can
    /// raise it, and each clears only its own flag, so one lane recovering
    /// cannot silence an offline drop the other is still living through.
    public var isShowingCachedContentOffline: Bool {
        isCatalogOffline || isSavedLaneOffline
    }

    private var isCatalogOffline = false
    private var isSavedLaneOffline = false

    /// True when the reader's last pull-to-refresh could not reach the origin
    /// for a reason other than being offline, while the catalog on screen was
    /// kept. Mirrors ``HomeModel/catalogRefreshFailed``.
    public private(set) var catalogRefreshFailed = false

    public var searchQuery: String = ""
    public var selectedCategory: String? = nil
    public var showSavedOnly: Bool = false

    private let repository: any LibraryRepository
    private let isGuest: Bool

    // Per-lane generation tokens. Each lane commits its result only while its
    // token is still current, so a stale completion cannot overwrite a newer
    // refresh, and a per-lane retry invalidates only its own in-flight load.
    @ObservationIgnored private var catalogGeneration: UInt64 = 0
    @ObservationIgnored private var savedGeneration: UInt64 = 0

    // MARK: - Init

    /// - Parameters:
    ///   - isGuest: when `true`, the private saved lane is absent rather than
    ///     loaded — a signed-out Library renders the public catalog fully and
    ///     never surfaces a private-lane error (D2-GUEST-SCOPE).
    public init(
        repository: any LibraryRepository,
        isGuest: Bool = false,
        savedBooks: SavedBooksStore? = nil
    ) {
        self.repository = repository
        self.isGuest = isGuest
        self.savedBooksStore = savedBooks ?? SavedBooksStore(repository: repository)
    }

    // MARK: - Derived data

    /// Alphabetically sorted list of unique categories across the catalog.
    public var allCategories: [String] {
        let cats = allBooks.flatMap { $0.categories }
        return Array(Set(cats)).sorted()
    }

    /// Catalog filtered by the current search query, category, and saved-only flag.
    public var filteredBooks: [BookCatalogItem] {
        var result = allBooks

        if !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            let q = searchQuery.lowercased()
            result = result.filter { book in
                book.title.lowercased().contains(q) ||
                book.author.lowercased().contains(q) ||
                book.tags.contains { $0.lowercased().contains(q) }
            }
        }

        if let category = selectedCategory {
            result = result.filter { $0.categories.contains(category) }
        }

        // Only ever filtered against a set the server actually answered with:
        // an unknown set filters to nothing, which reads as "you saved nothing".
        if isSavedFilterActive {
            result = result.filter { savedBookIds.contains($0.bookId) }
        }

        return result
    }

    // MARK: - Actions

    /// Fetches the catalog (public) and the saved set (private) as independent
    /// lanes.
    ///
    /// The lanes run concurrently and commit separately, so the cached catalog
    /// renders even when the saved lane fails — a 500 or 401 on the saved lane
    /// degrades the saved lane, not the tab (AGENTS §15). An offline refresh
    /// keeps BOTH the cached catalog and the last confirmed saved set on screen
    /// behind the quiet offline banner: unreachable is unknown, not empty, so
    /// nothing is adopted and no bookmark disappears. For guests the private
    /// lane is skipped entirely (absent, not errored). The catalog lane is a
    /// cache-first read.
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
            isSavedLaneOffline = false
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

    /// Reloads ONLY the public catalog lane, leaving the saved lane untouched.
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
            guard generation == catalogGeneration else { return } // superseded
            allBooks = payload.value
            // A cache-first repository answers offline successfully, labelled
            // `.offlineCache`; that label, not a thrown error, is the signal.
            isCatalogOffline = payload.origin == .offlineCache
            catalogRefreshFailed = false
            catalogState = .loaded
        } catch is CancellationError {
            return // benign stop — never a user-facing failure (AGENTS §9)
        } catch {
            guard generation == catalogGeneration else { return }
            let appErr = error as? AppError
            if case .offline? = appErr, !allBooks.isEmpty {
                // Offline with a prior catalog on screen: retain it behind the
                // quiet offline banner rather than replacing it with an error wall.
                isCatalogOffline = true
                catalogRefreshFailed = false
                catalogState = .loaded
            } else if refreshing, !allBooks.isEmpty {
                // The origin refused a refresh: keep the last confirmed catalog
                // and say the refresh failed (not offline).
                isCatalogOffline = false
                catalogRefreshFailed = true
                catalogState = .loaded
            } else {
                isCatalogOffline = false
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
            isSavedLaneOffline = false
            savedState = .loaded
        } catch is CancellationError {
            return
        } catch let appErr as AppError {
            guard generation == savedGeneration else { return }
            // Adopt NOTHING: a read that failed has no value, so the last
            // confirmed set and every bookmark drawn from it stand.
            if case .offline = appErr, !savedBookIds.isEmpty {
                isSavedLaneOffline = true
                savedState = .loaded
            } else {
                isSavedLaneOffline = false
                savedState = .error(appErr.errorDescription ?? appErr.code)
            }
        } catch {
            guard generation == savedGeneration else { return }
            isSavedLaneOffline = false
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
