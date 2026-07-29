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
    public func fetch() async {
        loadState = .loading
        do {
            async let catalogTask = repository.getCatalog()
            async let savedTask = repository.getSaved()
            let (catalog, saved) = try await (catalogTask, savedTask)
            allBooks = catalog
            savedBooksStore.adopt(saved)
            loadState = .loaded
        } catch let appErr as AppError {
            loadState = .error(appErr.errorDescription ?? appErr.code)
        } catch {
            loadState = .error(error.localizedDescription)
        }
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
