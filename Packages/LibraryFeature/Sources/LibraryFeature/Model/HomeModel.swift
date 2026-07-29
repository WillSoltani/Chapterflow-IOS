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
    public private(set) var savedBookIds: Set<String> = []

    /// True when the most recent refresh failed offline but cached content from a
    /// prior successful load is still on screen (DESIGN_LANGUAGE_SPEC §State
    /// treatments: offline shows cached content behind a quiet banner, never a
    /// modal wall). Drives the Home offline footnote banner. Owned solely by the
    /// public catalog lane so concurrent private lanes cannot race it.
    public private(set) var isShowingCachedContentOffline = false

    /// O(1) lookup map rebuilt once per fetch — avoids O(n×m) scan in `continueReadingBooks`.
    @ObservationIgnored private var bookMap: [String: BookCatalogItem] = [:]

    private let repository: any LibraryRepository
    private let isGuest: Bool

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
    public init(repository: any LibraryRepository, isGuest: Bool = false) {
        self.repository = repository
        self.isGuest = isGuest
    }

    // MARK: - Today-first structure (CF-050)

    /// The ordered content lanes of the Home screen. "Today" — what to read /
    /// continue NOW — always leads when the user has in-progress books, then the
    /// saved shelf, then the discover catalog. Empty lanes are omitted so the
    /// lead is always an actionable next step (DESIGN_LANGUAGE_SPEC: "remove one
    /// thing and it gets worse"; CF-050: Today-first Home).
    public enum HomeSection: String, CaseIterable, Hashable, Sendable {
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
        if !continueReadingBooks.isEmpty { sections.append(.today) }
        if !savedBooks.isEmpty { sections.append(.saved) }
        if !booksByCategory.isEmpty { sections.append(.discover) }
        return sections
    }

    /// True when a loaded screen has no actionable content in any lane — the
    /// signal to show the designed empty state instead of a bare scroll view.
    public var isContentEmpty: Bool { orderedSections.isEmpty }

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
    /// Uses the pre-built `bookMap` dictionary (O(1) per lookup) built in `fetch()`.
    public var continueReadingBooks: [(book: BookCatalogItem, progress: ProgressOverviewItem)] {
        progressItems
            .compactMap { item -> (BookCatalogItem, ProgressOverviewItem)? in
                guard let book = bookMap[item.bookId] else { return nil }
                return (book, item)
            }
            .sorted { ($0.1.lastReadAt ?? "") > ($1.1.lastReadAt ?? "") }
    }

    /// The user's saved books as full catalog items.
    public var savedBooks: [BookCatalogItem] {
        books.filter { savedBookIds.contains($0.bookId) }
    }

    /// Catalog grouped by primary category for the Discover section.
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

    // MARK: - Actions

    /// Fetches catalog, progress, and saved state as independent lanes.
    ///
    /// The lanes run concurrently but commit their results separately, so the
    /// public catalog renders even when a private lane fails, and vice versa.
    /// For guests the private lanes are skipped entirely (absent, not errored).
    public func fetch() async {
        catalogGeneration &+= 1
        let catalogGen = catalogGeneration
        catalogState = .loading

        guard !isGuest else {
            // Guest: only the public catalog loads. Private lanes are absent.
            progressState = .idle
            savedState = .idle
            progressItems = []
            savedBookIds = []
            await loadCatalog(generation: catalogGen)
            return
        }

        progressGeneration &+= 1
        savedGeneration &+= 1
        let progressGen = progressGeneration
        let savedGen = savedGeneration
        progressState = .loading
        savedState = .loading

        async let catalog: Void = loadCatalog(generation: catalogGen)
        async let progress: Void = loadProgress(generation: progressGen)
        async let saved: Void = loadSaved(generation: savedGen)
        _ = await (catalog, progress, saved)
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

    private func loadCatalog(generation: UInt64) async {
        do {
            let catalog = try await repository.getCatalog()
            guard generation == catalogGeneration else { return } // superseded
            books = catalog
            bookMap = Dictionary(uniqueKeysWithValues: catalog.map { ($0.bookId, $0) })
            isShowingCachedContentOffline = false
            catalogState = .loaded
        } catch is CancellationError {
            return // benign stop — never a user-facing failure (AGENTS §9)
        } catch let appErr as AppError {
            guard generation == catalogGeneration else { return }
            // Offline with a prior catalog on screen: retain it behind the quiet
            // offline banner rather than replacing it with an error wall.
            if case .offline = appErr, !books.isEmpty {
                isShowingCachedContentOffline = true
                catalogState = .loaded
            } else {
                isShowingCachedContentOffline = false
                catalogState = .error(appErr.errorDescription ?? appErr.code)
            }
        } catch {
            guard generation == catalogGeneration else { return }
            isShowingCachedContentOffline = false
            catalogState = .error(error.localizedDescription)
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
            savedBookIds = Set(saved)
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

    /// Optimistically toggles the saved state for a book.
    public func toggleSaved(bookId: String) async {
        let wasSaved = savedBookIds.contains(bookId)
        // Optimistic update
        if wasSaved { savedBookIds.remove(bookId) } else { savedBookIds.insert(bookId) }
        do {
            let updated = try await repository.toggleSaved(
                bookId: bookId,
                saved: !wasSaved,
                mutationKey: UUID().uuidString
            )
            savedBookIds = Set(updated)
        } catch {
            // Revert on failure
            if wasSaved { savedBookIds.insert(bookId) } else { savedBookIds.remove(bookId) }
        }
    }

    /// Applies a saved value another screen (Book Detail) had confirmed by the
    /// server, so the row behind that screen cannot keep contradicting it.
    public func applyConfirmedSavedState(bookId: String, saved: Bool) {
        if saved { savedBookIds.insert(bookId) } else { savedBookIds.remove(bookId) }
    }
}
