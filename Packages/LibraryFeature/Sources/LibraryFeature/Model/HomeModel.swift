import Foundation
import Observation
import Models
import CoreKit

/// Observable model driving ``HomeView``.
///
/// Loads catalog, per-book progress, and saved book IDs as INDEPENDENT lanes
/// (WP-DISCOVER-01, CF-040): the public catalog (guest-visible shelves) and the
/// private lanes (continue-reading / progress, saved) each carry their own
/// ``LibraryLaneState`` so a private-lane outage never blanks the public
/// catalog and never leaks its error into a sibling. Cached content is retained
/// through a transient failure; each lane can be retried on its own.
/// All mutations are on the main actor; the underlying repository is actor-isolated.
@Observable
@MainActor
public final class HomeModel {

    public typealias LoadState = LibraryLaneState

    // MARK: - Per-lane state (independent fault isolation)

    /// Public catalog lane — drives the whole-screen skeleton / error / empty
    /// treatment. Private lanes NEVER pull this down.
    public private(set) var catalogState: LibraryLaneState = .idle
    /// Private continue-reading / progress lane. Absent (`.idle`) for guests.
    public private(set) var progressState: LibraryLaneState = .idle
    /// Private saved-books lane. Absent (`.idle`) for guests.
    public private(set) var savedState: LibraryLaneState = .idle

    /// Whole-screen load state, projected from the PUBLIC catalog lane only, so
    /// a failed private lane can never blank the public shelves. Preserved for
    /// call sites (and the WP-DS-02 `HomeView` content switch) that read a
    /// single screen-level state.
    public var loadState: LoadState { catalogState }

    // MARK: - State

    public private(set) var books: [BookCatalogItem] = []
    public private(set) var progressItems: [ProgressOverviewItem] = []

    /// The saved-set owner shared with every screen handed the same instance —
    /// at minimum each ``BookDetailView`` pushed from this one — so a save made
    /// there is reflected here without a refresh, and vice versa. See
    /// ``SavedBooksStore`` for the exact scope of that guarantee.
    public let savedBooksStore: SavedBooksStore

    /// The saved books to display, read from the shared owner.
    public var savedBookIds: Set<String> { savedBooksStore.savedBookIds }

    /// Whether a save control may be rendered at all.
    ///
    /// The saved set is writable only once the server has confirmed it: before
    /// that there is no value to flip, so a bookmark would be a control that
    /// does nothing (AGENTS §3) drawn over a state nobody knows. The honest
    /// surface then is the saved lane's own inline error + retry
    /// (``shouldShowSavedError``). Mirrors `BookDetailModel.canToggleSaved`.
    public var canToggleSaved: Bool { savedBooksStore.hasConfirmedSet }

    /// The last save write that did not settle, or `nil` when none has.
    ///
    /// A failed save rolls the bookmark back to server truth; without this the
    /// rollback is all the reader gets — a bookmark that flips, plays a confirm
    /// haptic and springs back is indistinguishable from a bug (AGENTS §3, §15).
    /// The shelf renders it in the same designed treatment Book Detail uses.
    public private(set) var saveFailure: ShelfSaveFailure?

    /// True when the most recent refresh failed offline but cached content from a
    /// prior successful load is still on screen (DESIGN_LANGUAGE_SPEC §State
    /// treatments: offline shows cached content behind a quiet banner, never a
    /// modal wall). Drives the Home offline footnote banner. Owned solely by the
    /// public catalog lane so concurrent private lanes cannot race it.
    public private(set) var isShowingCachedContentOffline = false

    /// True when the reader's last pull-to-refresh could not reach the origin
    /// for a reason other than being offline (that one raises
    /// ``isShowingCachedContentOffline``), while the catalog already on screen
    /// was kept. The refresh gesture then ends with a notice, not in silence
    /// and not behind an error wall that would hide content that is still good.
    public private(set) var catalogRefreshFailed = false

    /// O(1) lookup map rebuilt once per fetch — avoids O(n×m) scan in `continueReadingBooks`.
    @ObservationIgnored private var bookMap: [String: BookCatalogItem] = [:]

    /// Catalog grouped by primary category for the Discover section, computed
    /// once per committed catalog (``commitCatalog(_:)``), never per read: Home's
    /// body reads it on every pass, and regrouping and resorting the whole
    /// catalogue each time was CL-137.
    public private(set) var booksByCategory: [(category: String, books: [BookCatalogItem])] = []

    /// How many times the category grouping has run. A counting seam for the
    /// memoization test only.
    @ObservationIgnored private(set) var categoryGroupingCount = 0

    private let repository: any LibraryRepository
    private let isGuest: Bool

    /// The Today lane (CL-108): due reviews, today's goal and the streak, or
    /// `nil` for a guest or a shell that injected no inputs. Its parts load
    /// alongside the library lanes and never gate them, nor each other.
    public let todayLane: HomeTodayLaneModel?

    // Per-lane generation tokens. Each lane commits its result only while its
    // token is still current, so a stale completion cannot overwrite a newer
    // refresh, and a per-lane retry invalidates only its own in-flight load.
    @ObservationIgnored private var catalogGeneration: UInt64 = 0
    @ObservationIgnored private var progressGeneration: UInt64 = 0
    @ObservationIgnored private var savedGeneration: UInt64 = 0

    // MARK: - Init

    /// - Parameters:
    ///   - repository: the library data source.
    ///   - isGuest: when `true`, the private lanes (progress / saved) are absent
    ///     rather than loaded — a signed-out Home renders the public catalog
    ///     fully and never surfaces a private-lane error (D2-GUEST-SCOPE).
    ///   - savedBooks: the saved-books owner to share. Pass the SAME instance to
    ///     every screen that should converge on one saved set (at minimum the
    ///     ``BookDetailView`` this screen pushes); omit it to own a private one.
    ///   - today: the Today lane's inputs from the session's engagement graph.
    ///     Ignored for a guest: guests get no Today lane.
    public init(
        repository: any LibraryRepository,
        isGuest: Bool = false,
        savedBooks: SavedBooksStore? = nil,
        today: HomeTodayInputs? = nil
    ) {
        self.repository = repository
        self.isGuest = isGuest
        self.savedBooksStore = savedBooks ?? SavedBooksStore(repository: repository)
        self.todayLane = isGuest ? nil : today.map(HomeTodayLaneModel.init(inputs:))
    }

    // MARK: - Today-first structure (CF-050)

    /// The ordered content lanes of the Home screen. "Today" — what to read /
    /// continue NOW — always leads when the user has in-progress books, then the
    /// saved shelf, then the discover catalog. Empty lanes are omitted so the
    /// lead is always an actionable next step (DESIGN_LANGUAGE_SPEC: "remove one
    /// thing and it gets worse"; CF-050: Today-first Home).
    public enum HomeSection: String, CaseIterable, Hashable, Sendable {
        /// The Today lane (CL-108): due reviews, today's goal, the streak.
        /// Present for a signed-in reader whose shell injected its inputs; it
        /// leads, and its due part is always an action (start the reviews).
        case todayLane
        /// Continue-reading rail — the next meaningful action.
        case today
        /// Saved books ("Your Library").
        case saved
        /// Catalog grouped by category.
        case discover
    }

    /// The present, ordered Home lanes (Today-first). Omits empty lanes.
    public var orderedSections: [HomeSection] {
        var sections: [HomeSection] = []
        if todayLane != nil { sections.append(.todayLane) }
        if !continueReadingBooks.isEmpty { sections.append(.today) }
        if !savedBooks.isEmpty { sections.append(.saved) }
        if !booksByCategory.isEmpty { sections.append(.discover) }
        return sections
    }

    /// True when a loaded screen has no actionable content in any library lane
    /// — the signal to show the designed empty state instead of a bare scroll
    /// view. The Today lane is not library content: it is drawn above that
    /// state rather than standing in for it.
    public var isContentEmpty: Bool { orderedSections.allSatisfy { $0 == .todayLane } }

    // MARK: - Inline lane-error visibility (fault isolation — CF-040)

    /// Whether the Continue Reading lane should surface its inline error+retry
    /// row. A lane that errored on a REFRESH but still has cached cards visible
    /// stays QUIET: the row would otherwise sit directly above the very content
    /// it claims failed to load — a false-failure message contradicting valid
    /// data (AGENTS §3 truthful states, §15 cached content survives a transient
    /// failure). The lane state still RECORDS the error so pull-to-refresh can
    /// recover it; only the row is gated. It appears solely when the lane errored
    /// with nothing cached to fall back on (e.g. a first load with an empty cache).
    public var shouldShowProgressError: Bool {
        progressState.isError && continueReadingBooks.isEmpty
    }

    /// Whether the saved lane ("Your Library") should surface its inline error
    /// row — only when it errored AND the saved shelf has no cached books to
    /// show, so the message never contradicts a still-populated shelf.
    public var shouldShowSavedError: Bool {
        savedState.isError && savedBooks.isEmpty
    }

    // MARK: - Derived data

    /// Books the user is currently reading, sorted by most-recently-opened first.
    ///
    /// Every row the server reported is here. A row whose book the catalog does
    /// not list (withdrawn, not yet in this device's catalog, or a catalog that
    /// has not loaded) still appears: it is paired with
    /// ``BookCatalogItem/progressOnly(bookId:)``, which carries its `bookId` and
    /// nothing the app does not know, so its card opens that book and shows a
    /// neutral label instead of a title. Dropping it would silently lose a book
    /// the reader is in the middle of.
    ///
    /// Uses the pre-built `bookMap` dictionary (O(1) per lookup) built in `fetch()`.
    public var continueReadingBooks: [(book: BookCatalogItem, progress: ProgressOverviewItem)] {
        progressItems
            .map { item -> (BookCatalogItem, ProgressOverviewItem) in
                (bookMap[item.bookId] ?? .progressOnly(bookId: item.bookId), item)
            }
            .sorted { ($0.1.lastReadAt ?? "") > ($1.1.lastReadAt ?? "") }
    }

    /// The user's saved books as full catalog items.
    public var savedBooks: [BookCatalogItem] {
        books.filter { savedBookIds.contains($0.bookId) }
    }

    private func groupByCategory(_ catalog: [BookCatalogItem]) -> [(category: String, books: [BookCatalogItem])] {
        categoryGroupingCount += 1
        var grouped: [String: [BookCatalogItem]] = [:]
        for book in catalog {
            let cat = book.categories.first ?? "Other"
            grouped[cat, default: []].append(book)
        }
        return grouped
            .map { (category: $0.key, books: $0.value) }
            .sorted { $0.category < $1.category }
    }

    // MARK: - Actions

    /// Fetches catalog, progress, and saved state as independent lanes.
    ///
    /// The lanes run concurrently but commit their results separately, so the
    /// public catalog renders even when a private lane fails, and vice versa.
    /// For guests the private lanes are skipped entirely (absent, not errored).
    /// The catalog lane is a cache-first read.
    public func fetch() async {
        await load(refreshingCatalog: false)
    }

    /// Pull-to-refresh: the same lanes as ``fetch()``, but the catalog comes
    /// from ``LibraryRepository/refreshCatalog()``, so it reaches the origin
    /// instead of being answered by the cache the screen was already showing.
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
            // Guest: only the public catalog loads. Private lanes are absent.
            progressState = .idle
            savedState = .idle
            progressItems = []
            savedBooksStore.reset()
            await loadCatalog(generation: catalogGen, refreshing: refreshingCatalog)
            return
        }

        progressGeneration &+= 1
        savedGeneration &+= 1
        let progressGen = progressGeneration
        let savedGen = savedGeneration
        progressState = .loading
        savedState = .loading

        async let catalog: Void = loadCatalog(generation: catalogGen, refreshing: refreshingCatalog)
        async let progress: Void = loadProgress(generation: progressGen)
        async let saved: Void = loadSaved(generation: savedGen)
        async let today: Void = loadToday(refreshing: refreshingCatalog)
        _ = await (catalog, progress, saved, today)
    }

    /// The Today lane's parts, beside (never in front of) the library lanes.
    private func loadToday(refreshing: Bool) async {
        await todayLane?.load(refreshing: refreshing)
    }

    /// Reloads ONLY the public catalog lane, leaving the private lanes untouched.
    public func retryCatalog() async {
        catalogGeneration &+= 1
        let generation = catalogGeneration
        catalogState = .loading
        await loadCatalog(generation: generation)
    }

    /// Reloads ONLY the private progress lane. No-op for guests.
    public func retryProgress() async {
        guard !isGuest else { return }
        progressGeneration &+= 1
        let generation = progressGeneration
        progressState = .loading
        await loadProgress(generation: generation)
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

    /// - Parameter refreshing: `true` for pull-to-refresh (origin), `false` for
    ///   the cache-first read.
    private func loadCatalog(generation: UInt64, refreshing: Bool = false) async {
        do {
            let payload: LibraryPayload<[BookCatalogItem]>
            if refreshing {
                payload = try await repository.refreshCatalog()
            } else {
                payload = try await repository.loadCatalog()
            }
            guard generation == catalogGeneration else { return } // superseded
            commitCatalog(payload.value)
            // Provenance, not the absence of an error, says whether this is
            // current: a cache-first repository answers offline SUCCESSFULLY
            // off its disk cache, labelled `.offlineCache`. `.unknown` keeps the
            // pre-provenance behaviour (no claim either way).
            isShowingCachedContentOffline = payload.origin == .offlineCache
            catalogRefreshFailed = false
            catalogState = .loaded
        } catch is CancellationError {
            return // benign stop — never a user-facing failure (AGENTS §9)
        } catch {
            guard generation == catalogGeneration else { return }
            catalogFailed(error, refreshing: refreshing)
        }
    }

    private func commitCatalog(_ catalog: [BookCatalogItem]) {
        books = catalog
        bookMap = Dictionary(uniqueKeysWithValues: catalog.map { ($0.bookId, $0) })
        booksByCategory = groupByCategory(catalog)
    }

    private func catalogFailed(_ error: any Error, refreshing: Bool) {
        let appErr = error as? AppError
        if case .offline? = appErr, !books.isEmpty {
            // Offline with a prior catalog on screen: retain it behind the quiet
            // offline banner rather than replacing it with an error wall.
            isShowingCachedContentOffline = true
            catalogRefreshFailed = false
            catalogState = .loaded
        } else if refreshing, !books.isEmpty {
            // A refresh the origin refused: the catalog on screen is still the
            // last one confirmed, so it stays, and the notice says the refresh
            // failed. It is not offline, so the offline banner does not claim it.
            isShowingCachedContentOffline = false
            catalogRefreshFailed = true
            catalogState = .loaded
        } else {
            isShowingCachedContentOffline = false
            catalogRefreshFailed = false
            catalogState = .error(appErr.map { $0.errorDescription ?? $0.code } ?? error.localizedDescription)
        }
    }

    private func loadProgress(generation: UInt64) async {
        do {
            let progress = try await repository.getProgressOverview()
            guard generation == progressGeneration else { return }
            progressItems = progress.progress
            progressState = .loaded
        } catch is CancellationError {
            return
        } catch let appErr as AppError {
            guard generation == progressGeneration else { return }
            // Retain cached progress through an offline refresh; never erase it.
            if case .offline = appErr, !progressItems.isEmpty {
                progressState = .loaded
            } else {
                progressState = .error(appErr.errorDescription ?? appErr.code)
            }
        } catch {
            guard generation == progressGeneration else { return }
            progressState = .error(error.localizedDescription)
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

    /// Optimistically toggles the saved state for a book through the shared owner,
    /// so every screen reading that owner flips with it and settles together.
    ///
    /// The outcome is returned rather than swallowed: `.notLoaded` means the tap
    /// had nothing to flip, which callers must prevent by gating the control on
    /// ``canToggleSaved`` instead of rendering a bookmark that does nothing.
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

// MARK: - Continue Reading for a book the catalog does not list

public extension BookCatalogItem {
    /// The stand-in ``HomeModel/continueReadingBooks`` pairs with a progress row
    /// whose book is not in the loaded catalog. It carries the `bookId` (so the
    /// card opens that book) and nothing else it could not know: no title, no
    /// author, no categories, no cover, no chapter count, an unrecognised variant
    /// family. ``isUntitled`` is how a card knows to show a neutral label.
    static func progressOnly(bookId: String) -> BookCatalogItem {
        BookCatalogItem(
            bookId: bookId, title: "", author: "", categories: [], tags: [],
            cover: nil, variantFamily: .unknown("")
        )
    }

    /// `true` for a catalog item with no title to show: the
    /// ``progressOnly(bookId:)`` stand-in, or a row the server sent untitled.
    var isUntitled: Bool { title.isEmpty }
}
