import Foundation
import Observation
import Models
import CoreKit

/// Observable model driving ``LibraryView``.
///
/// Maintains the full book catalog and saved-state, with client-side
/// search (title / author / tags) and category / saved-only filters.
@Observable
@MainActor
public final class LibraryModel {

    public enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    // MARK: - State

    public private(set) var loadState: LoadState = .idle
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

    /// True when the last refresh could not reach the server but content from a
    /// prior successful load — the cached catalog and every bookmark on it — is
    /// still on screen. Drives the quiet offline banner instead of an error wall
    /// (DESIGN_LANGUAGE_SPEC §State treatments; AGENTS §15).
    public private(set) var isShowingCachedContentOffline = false

    public var searchQuery: String = ""
    public var selectedCategory: String? = nil
    public var showSavedOnly: Bool = false

    private let repository: any LibraryRepository

    // MARK: - Init

    public init(repository: any LibraryRepository, savedBooks: SavedBooksStore? = nil) {
        self.repository = repository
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

        if showSavedOnly {
            result = result.filter { savedBookIds.contains($0.bookId) }
        }

        return result
    }

    // MARK: - Actions

    /// Fetches catalog and saved state concurrently.
    ///
    /// The two lanes are gathered concurrently and committed together in one
    /// deterministic step, so neither can race the other into the screen state.
    /// An offline refresh keeps BOTH the cached catalog and the last confirmed
    /// saved set on screen behind the quiet offline banner: unreachable is
    /// unknown, not empty, so nothing is adopted and no bookmark disappears
    /// (AGENTS §15). Any other failure keeps the error wall it has always shown.
    public func fetch() async {
        loadState = .loading
        async let catalogTask = catalogOutcome()
        async let savedTask = savedOutcome()
        let (catalog, saved) = await (catalogTask, savedTask)
        commit(catalog: catalog, saved: saved)
    }

    private func catalogOutcome() async -> Result<[BookCatalogItem], any Error> {
        do { return .success(try await repository.getCatalog()) } catch { return .failure(error) }
    }

    private func savedOutcome() async -> Result<[String], any Error> {
        do { return .success(try await repository.getSaved()) } catch { return .failure(error) }
    }

    private func commit(
        catalog: Result<[BookCatalogItem], any Error>,
        saved: Result<[String], any Error>
    ) {
        var isOffline = false
        var failure: String?

        switch catalog {
        case .success(let books):
            allBooks = books
        case .failure(let error):
            if error is CancellationError { return } // benign stop (AGENTS §9)
            if Self.isOffline(error), !allBooks.isEmpty {
                isOffline = true
            } else {
                failure = Self.message(for: error)
            }
        }

        switch saved {
        case .success(let ids):
            savedBooksStore.adopt(ids)
        case .failure(let error):
            if error is CancellationError { return }
            // Deliberately adopt NOTHING: a read that failed has no value, so
            // the last confirmed set and every bookmark drawn from it stand.
            if Self.isOffline(error) {
                isOffline = true
            } else if failure == nil {
                failure = Self.message(for: error)
            }
        }

        loadState = failure.map(LoadState.error) ?? .loaded
        isShowingCachedContentOffline = isOffline && failure == nil
    }

    private static func isOffline(_ error: any Error) -> Bool {
        guard let appError = error as? AppError, case .offline = appError else { return false }
        return true
    }

    private static func message(for error: any Error) -> String {
        guard let appError = error as? AppError else { return error.localizedDescription }
        return appError.errorDescription ?? appError.code
    }

    /// Optimistically toggles the saved state for a book through the shared owner.
    ///
    /// Returns how the write settled; `.notLoaded` means the tap had nothing to
    /// flip, which callers prevent by gating the control on ``canToggleSaved``.
    @discardableResult
    public func toggleSaved(bookId: String) async -> SavedBooksStore.WriteOutcome {
        await savedBooksStore.toggle(bookId)
    }
}
