import SwiftUI
import Models
import DesignSystem
import CoreKit
import AIFeature
import Persistence

/// All books in a single category, reached by tapping a category on Discover.
///
/// Shows a searchable, sorted list using ``BookCardView`` rows and routes
/// taps into ``BookDetailView``.
public struct CategoryDetailView: View {

    let category: String
    let books: [BookCatalogItem]
    let savedBookIds: Set<String>
    /// The shared saved-books owner, forwarded to Book Detail so a save made
    /// there converges on this list without a refresh.
    let savedBooks: SavedBooksStore?
    let progressItems: [ProgressOverviewItem]
    let bookDetailRepository: any BookDetailRepository
    let aiRepository: (any AIRepository)?
    let preferences: AppPreferences
    let store: KeyValueStore
    let downloadManager: DownloadManager?
    let accountID: String?
    let isGuest: Bool
    let workPermit: SessionWorkPermit
    /// `nil` when the presenting screen has no honest save control to offer
    /// (no confirmed saved set, or a guest with no auth gate): the rows then
    /// render no bookmark rather than one that does nothing (AGENTS §3).
    let onToggleSaved: ((String) -> Void)?
    /// The presenting screen's save that did not settle.
    ///
    /// This screen renders a live bookmark wired to the presenting screen's
    /// handler, but that screen's own notice is behind this one once it is
    /// pushed. Without this the tap made HERE is answered on a screen the reader
    /// has already left: the bookmark flips, snaps back to server truth, and
    /// nothing visible says why (AGENTS §3, §15).
    let saveFailure: ShelfSaveFailure?
    /// Re-drives the save for one book, for the notice's retry.
    ///
    /// Separate from ``onToggleSaved`` on purpose: the bookmark is withdrawn
    /// whenever the presenting screen has no confirmed saved set, but a notice
    /// must never be rendered without the retry its copy promises.
    let onRetrySave: ((String) -> Void)?
    let onOpenReader: ((String, Int, VariantFamily) -> Void)?
    let onShowPaywall: (() -> Void)?
    let onSignInRequired: ((String, VariantFamily) -> Void)?

    @State private var searchQuery: String = ""
    @State private var router = Router()

    public init(
        category: String,
        books: [BookCatalogItem],
        savedBookIds: Set<String> = [],
        savedBooks: SavedBooksStore? = nil,
        progressItems: [ProgressOverviewItem] = [],
        bookDetailRepository: any BookDetailRepository,
        aiRepository: (any AIRepository)? = nil,
        preferences: AppPreferences,
        store: KeyValueStore,
        downloadManager: DownloadManager? = nil,
        accountID: String? = nil,
        isGuest: Bool = false,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        saveFailure: ShelfSaveFailure? = nil,
        onToggleSaved: ((String) -> Void)? = nil,
        onRetrySave: ((String) -> Void)? = nil,
        onOpenReader: ((String, Int, VariantFamily) -> Void)? = nil,
        onShowPaywall: (() -> Void)? = nil,
        onSignInRequired: ((String, VariantFamily) -> Void)? = nil
    ) {
        self.category = category
        self.books = books
        self.savedBookIds = savedBookIds
        self.savedBooks = savedBooks
        self.progressItems = progressItems
        self.bookDetailRepository = bookDetailRepository
        self.aiRepository = aiRepository
        self.preferences = preferences
        self.store = store
        self.downloadManager = downloadManager
        self.accountID = accountID
        self.isGuest = isGuest
        self.workPermit = workPermit
        self.saveFailure = saveFailure
        self.onToggleSaved = onToggleSaved
        self.onRetrySave = onRetrySave
        self.onOpenReader = onOpenReader
        self.onShowPaywall = onShowPaywall
        self.onSignInRequired = onSignInRequired
    }

    // MARK: - Filtered

    private var filteredBooks: [BookCatalogItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return books }
        return books.filter {
            $0.title.lowercased().contains(q) ||
            $0.author.lowercased().contains(q) ||
            $0.tags.contains { $0.lowercased().contains(q) }
        }
    }

    // MARK: - Body

    public var body: some View {
        NavigationStack(path: $router.path) {
            VStack(spacing: 0) {
                // A save that did not settle answers the reader's own tap, so it
                // leads. It sits ABOVE the list rather than inside it so a search
                // that filters every row away — or an empty category — cannot
                // take the answer off screen with them.
                if let saveFailureNotice {
                    saveFailureNotice
                        .padding(.horizontal, Space.md)
                        .padding(.vertical, Space.sm)
                }
                categoryContent
            }
            .navigationTitle(category)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
            .searchable(text: $searchQuery, prompt: "Search in \(category)…")
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .bookDetail(let bookId):
                    BookDetailView(
                        bookId: bookId,
                        repository: bookDetailRepository,
                        savedBooks: savedBooks,
                        aiRepository: aiRepository,
                        preferences: preferences,
                        store: store,
                        downloadManager: downloadManager,
                        accountID: accountID,
                        isGuest: isGuest,
                        workPermit: workPermit,
                        onOpenReader: onOpenReader,
                        onShowPaywall: onShowPaywall,
                        onSignInRequired: onSignInRequired
                    )
                case .globalSearch:
                    EmptyView()
                case .categoryDetail:
                    EmptyView()
                case .notebook:
                    // Only the Library tab pushes the notebook; it owns the one
                    // NotebookModel, so this stack has nothing to render.
                    EmptyView()
                }
            }
        }
    }

    // MARK: - Failed save (the same treatment Book Detail and the shelves use)

    /// The failed-save notice this screen renders, or `nil` when nothing failed.
    ///
    /// Concrete rather than `some View` so a test can prove the PUSHED screen —
    /// not only the root screen behind it — carries the failure, names the book
    /// whose save failed, and offers a retry that re-drives THAT write. The
    /// rollback restored the pre-tap value, so one more toggle asks for exactly
    /// what the reader asked the first time.
    var saveFailureNotice: ShelfSaveFailureNotice? {
        guard let saveFailure, let onRetrySave else { return nil }
        return ShelfSaveFailureNotice(
            failure: saveFailure,
            identifierPrefix: "category-save-failure"
        ) {
            onRetrySave(saveFailure.bookId)
        }
    }

    // MARK: - Book list

    @ViewBuilder
    private var categoryContent: some View {
        if filteredBooks.isEmpty {
            ContentUnavailableView.search(text: searchQuery)
        } else {
            bookList
        }
    }

    private var bookList: some View {
        List {
            ForEach(filteredBooks) { book in
                BookCardView(
                    book: book,
                    progress: progressItem(for: book.bookId),
                    isSaved: savedBookIds.contains(book.bookId),
                    onSave: saveAction(for: book.bookId),
                    onTap: { router.push(LibraryRoute.bookDetail(bookId: book.bookId)) }
                )
                .listRowInsets(EdgeInsets(
                    top: 0,
                    leading: .cfSpacing16,
                    bottom: 0,
                    trailing: .cfSpacing16
                ))
                .listRowBackground(Color.cfBackground)
                .contextMenu {
                    contextMenu(for: book)
                }
            }
        }
        .listStyle(.plain)
        .animation(.default, value: filteredBooks.map(\.bookId))
    }

    // MARK: - Helpers

    private func progressItem(for bookId: String) -> ProgressOverviewItem? {
        progressItems.first { $0.bookId == bookId }
    }

    /// The bookmark action for one row, or `nil` when the presenting screen
    /// offered none — the affordance is then absent rather than inert.
    private func saveAction(for bookId: String) -> (() -> Void)? {
        guard let onToggleSaved else { return nil }
        return { onToggleSaved(bookId) }
    }

    @ViewBuilder
    private func contextMenu(for book: BookCatalogItem) -> some View {
        let saved = savedBookIds.contains(book.bookId)
        if let save = saveAction(for: book.bookId) {
            Button(action: save) {
                Label(saved ? "Remove from Saved" : "Save",
                      systemImage: saved ? "bookmark.slash" : "bookmark")
            }
        }
        Button {
            router.push(LibraryRoute.bookDetail(bookId: book.bookId))
        } label: {
            Label("Open Book", systemImage: "book")
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Category detail — loaded") {
    CategoryDetailView(
        category: "Productivity",
        books: PreviewData.books,
        savedBookIds: ["b-deep-work"],
        progressItems: [PreviewData.atomicHabitsProgress],
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.category."),
        store: KeyValueStore(keyPrefix: "preview.category."),
        onToggleSaved: { _ in }
    )
}

#Preview("Category detail — save failed on this screen") {
    CategoryDetailView(
        category: "Productivity",
        books: PreviewData.books,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.category."),
        store: KeyValueStore(keyPrefix: "preview.category."),
        saveFailure: ShelfSaveFailure(
            bookId: "b-atomic-habits",
            error: UserFacingError(category: .connection)
        ),
        onToggleSaved: { _ in },
        onRetrySave: { _ in }
    )
}

#Preview("Category detail — dark mode") {
    CategoryDetailView(
        category: "Productivity",
        books: PreviewData.books,
        bookDetailRepository: PreviewData.bookDetailFreeLocked,
        preferences: AppPreferences(keyPrefix: "preview.category."),
        store: KeyValueStore(keyPrefix: "preview.category."),
        onToggleSaved: { _ in }
    )
    .preferredColorScheme(.dark)
}

#Preview("Category detail — XXL text") {
    CategoryDetailView(
        category: "Psychology",
        books: PreviewData.books,
        bookDetailRepository: PreviewData.bookDetailFreeLocked,
        preferences: AppPreferences(keyPrefix: "preview.category."),
        store: KeyValueStore(keyPrefix: "preview.category."),
        onToggleSaved: { _ in }
    )
    .dynamicTypeSize(.accessibility3)
}
#endif
