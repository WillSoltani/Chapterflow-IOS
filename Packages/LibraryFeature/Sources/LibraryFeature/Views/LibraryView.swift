import SwiftUI
import Models
import DesignSystem
import CoreKit
import AIFeature
import Persistence
#if canImport(UIKit)
import UIKit
#endif

/// The Library tab: a searchable, filterable catalog of all books.
///
/// Supports:
/// - Full-text search across title, author, and tags (inline filter).
/// - Global search (books + chapters) via the search button → ``GlobalSearchView``.
/// - Category chip filters.
/// - A "Saved" toggle to show only bookmarked books.
/// - Long-press / context-menu: save, start reading.
public struct LibraryView: View {

    @State private var model: LibraryModel
    /// Fires the bookmark haptic (`Haptics.bookmarkPlaced`) on a CONFIRMED save.
    @State private var saveHapticTick = 0
    private let router: Router

    private let repository: any LibraryRepository
    private let bookDetailRepository: any BookDetailRepository
    private let aiRepository: (any AIRepository)?
    private let preferences: AppPreferences
    private let store: KeyValueStore
    private let downloadManager: DownloadManager?
    private let accountID: String?
    private let isGuest: Bool
    private let analytics: any AnalyticsClient
    private let workPermit: SessionWorkPermit
    private let onOpenReader: ((String, Int, VariantFamily) -> Void)?
    private let onShowPaywall: (() -> Void)?
    private let onRequireAuth: (() -> Void)?
    private let onSignInRequired: ((String, VariantFamily) -> Void)?

    /// - Parameter savedBooks: the saved-books owner this tab and every Book
    ///   Detail it pushes read and write. Omit it and the tab owns a private
    ///   store — convergence is then guaranteed within THIS navigation stack,
    ///   with other tabs converging when their own `.task` re-reads the lane.
    ///   Pass one shared instance to hoist a single owner across tabs.
    public init(
        repository: any LibraryRepository,
        bookDetailRepository: any BookDetailRepository,
        router: Router? = nil,
        aiRepository: (any AIRepository)? = nil,
        preferences: AppPreferences,
        store: KeyValueStore,
        downloadManager: DownloadManager? = nil,
        accountID: String? = nil,
        isGuest: Bool = false,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        savedBooks: SavedBooksStore? = nil,
        onOpenReader: ((String, Int, VariantFamily) -> Void)? = nil,
        onShowPaywall: (() -> Void)? = nil,
        onRequireAuth: (() -> Void)? = nil,
        onSignInRequired: ((String, VariantFamily) -> Void)? = nil
    ) {
        _model = State(initialValue: LibraryModel(
            repository: repository,
            isGuest: isGuest,
            savedBooks: savedBooks
                ?? SavedBooksStore(repository: repository, workPermit: workPermit)
        ))
        // App composition injects AppModel.libraryRouter. The fallback exists
        // only for isolated previews and render tests.
        self.router = router ?? Router()
        self.repository = repository
        self.bookDetailRepository = bookDetailRepository
        self.aiRepository = aiRepository
        self.preferences = preferences
        self.store = store
        self.downloadManager = downloadManager
        self.accountID = accountID
        self.isGuest = isGuest
        self.analytics = analytics
        self.workPermit = workPermit
        self.onOpenReader = onOpenReader
        self.onShowPaywall = onShowPaywall
        self.onRequireAuth = onRequireAuth
        self.onSignInRequired = onSignInRequired
    }

    #if DEBUG
    /// Test-only accessor for the view's owned model, so a view-level test can
    /// prove what this view actually hands to its rows.
    var testModel: LibraryModel { model }
    #endif

    // MARK: - Save control wiring

    /// Whether a bookmark on this screen can do anything at all: a guest's tap
    /// opens the auth gate (live only when that gate is wired), and a signed-in
    /// reader's tap needs a server-confirmed saved set to flip. Without either
    /// there is nothing to render but an inert control (AGENTS §3).
    var canSaveFromShelf: Bool {
        isGuest ? onRequireAuth != nil : model.canToggleSaved
    }

    /// The bookmark action for one row, or `nil` when no honest control exists.
    func saveAction(for bookId: String) -> (() -> Void)? {
        guard canSaveFromShelf else { return nil }
        return { performSave(bookId) }
    }

    /// Whether the "Saved" filter chip is offered.
    ///
    /// Same honesty rule as the bookmark itself: the chip claims the app knows
    /// which books the account saved, so it is withdrawn while that set is
    /// unknown (a saved lane that never confirmed — offline, 401, 500). Showing
    /// it there would filter the shelf against an empty *unknown* set and answer
    /// "No Results for 'saved books'", stating the account has nothing saved at
    /// the one moment the app provably does not know (AGENTS §3, §15). The
    /// saved-lane error row with its retry is what the reader gets instead.
    var showsSavedFilterChip: Bool { model.canFilterBySaved }

    /// The bookmark handler handed to child screens, `nil` when the affordance
    /// must not be rendered at all.
    private var shelfSaveHandler: ((String) -> Void)? {
        guard canSaveFromShelf else { return nil }
        return { performSave($0) }
    }

    /// Runs the write and answers it honestly: the bookmark flips optimistically
    /// (the model owns that), the confirm haptic waits for the server, and a
    /// write that fails leaves ``LibraryModel/saveFailure`` for
    /// ``saveFailureNotice`` to render — never a silent snap-back (AGENTS §14
    /// "success follows real success").
    private func performSave(_ bookId: String) {
        guard !isGuest else { onRequireAuth?(); return }
        Task {
            let outcome = await model.toggleSaved(bookId: bookId)
            if outcome.playsSaveConfirmationHaptic { saveHapticTick &+= 1 }
        }
    }

    /// The category screen this tab pushes.
    ///
    /// Internal and concretely typed so a test can prove what the pushed screen
    /// is actually handed — above all the failed-save notice, which this screen's
    /// own copy cannot show once it is behind that one.
    func categoryDetailView(for category: String) -> CategoryDetailView {
        CategoryDetailView(
            category: category,
            books: model.allBooks.filter { $0.categories.contains(category) },
            savedBookIds: model.savedBookIds,
            savedBooks: model.savedBooksStore,
            bookDetailRepository: bookDetailRepository,
            aiRepository: aiRepository,
            preferences: preferences,
            store: store,
            downloadManager: downloadManager,
            accountID: accountID,
            isGuest: isGuest,
            workPermit: workPermit,
            saveFailure: model.saveFailure,
            onToggleSaved: shelfSaveHandler,
            // Unconditional: the notice must never promise a retry it cannot run,
            // even in the states where the bookmark itself is withdrawn.
            onRetrySave: { performSave($0) },
            onOpenReader: onOpenReader,
            onShowPaywall: onShowPaywall,
            onSignInRequired: onSignInRequired
        )
    }

    /// The failed-save notice, or nothing when no save has failed. Retrying
    /// re-drives the write for that book: the rollback restored the pre-tap
    /// value, so one more toggle asks for exactly what was asked the first time.
    @ViewBuilder
    var saveFailureNotice: some View {
        if let failure = model.saveFailure {
            ShelfSaveFailureNotice(
                failure: failure,
                identifierPrefix: "library-save-failure"
            ) {
                performSave(failure.bookId)
            }
        }
    }

    public var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router.path) {
            content
                .navigationTitle("Library")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
                .searchable(text: $model.searchQuery, prompt: "Filter books, authors, tags…")
                .toolbar { toolbarContent }
                .refreshable { await model.fetch() }
                .cfHaptic(.bookmarkPlaced, trigger: saveHapticTick)
                .navigationDestination(for: LibraryRoute.self) { route in
                    switch route {
                    case .bookDetail(let bookId):
                        BookDetailView(
                            bookId: bookId,
                            repository: bookDetailRepository,
                            savedBooks: model.savedBooksStore,
                            aiRepository: aiRepository,
                            preferences: preferences,
                            store: store,
                            downloadManager: downloadManager,
                            accountID: accountID,
                            isGuest: isGuest,
                            analytics: analytics,
                            workPermit: workPermit,
                            onOpenReader: onOpenReader,
                            onShowPaywall: onShowPaywall,
                            onSignInRequired: onSignInRequired
                        )
                    case .globalSearch:
                        GlobalSearchView(
                            repository: repository,
                            kvStore: store,
                            // No `onOpenChapter`: `LibraryRoute` carries no
                            // chapter, so a chapter hit opens the book and the
                            // row says exactly that rather than promising a
                            // destination this route cannot reach.
                            onOpenBook: { bookId in
                                router.push(LibraryRoute.bookDetail(bookId: bookId))
                            }
                        )
                    case .categoryDetail(let category):
                        categoryDetailView(for: category)
                    }
                }
        }
        .task { await model.fetch() }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.loadState {
        case .idle:
            BookListSkeleton()
                .padding(.top, .cfSpacing8)
        case .loading where model.allBooks.isEmpty:
            BookListSkeleton()
                .padding(.top, .cfSpacing8)
        case .error(let msg):
            errorView(msg)
        default:
            catalogList
        }
    }

    private var catalogList: some View {
        List {
            // Offline refresh: the cached catalog and the bookmarks confirmed
            // before the drop stay on screen behind this quiet banner rather
            // than being replaced by an error wall or silently emptied.
            if model.isShowingCachedContentOffline {
                Section {
                    OfflineBannerView(isOffline: true)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .listRowInsets(EdgeInsets(top: .cfSpacing8, leading: .cfSpacing16,
                                                  bottom: 0, trailing: .cfSpacing16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            // A save that did not settle answers the reader's own tap, so it
            // leads: the bookmark has already rolled back to server truth by the
            // time this appears, and this is what says why.
            if model.saveFailure != nil {
                Section {
                    saveFailureNotice
                        .listRowInsets(EdgeInsets(top: .cfSpacing8, leading: .cfSpacing16,
                                                  bottom: 0, trailing: .cfSpacing16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            // The saved lane degrades on its own: when it has nothing to show
            // and failed, it says so HERE, with a retry that reloads only that
            // lane — the cached catalog below is untouched (AGENTS §15).
            if model.shouldShowSavedError {
                Section {
                    savedLaneErrorRow
                        .listRowInsets(EdgeInsets(top: .cfSpacing8, leading: .cfSpacing16,
                                                  bottom: 0, trailing: .cfSpacing16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            // Category filter chips
            if !model.allCategories.isEmpty {
                Section {
                    categoryChips
                        .listRowInsets(EdgeInsets(top: .cfSpacing8, leading: .cfSpacing16,
                                                  bottom: .cfSpacing8, trailing: .cfSpacing16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }

            }

            if model.filteredBooks.isEmpty {
                Section {
                    emptyFilterResult
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            } else {
                Section {
                    ForEach(model.filteredBooks) { book in
                        BookCardView(
                            book: book,
                            isSaved: model.savedBookIds.contains(book.bookId),
                            onSave: saveAction(for: book.bookId),
                            onTap: {
                                router.push(LibraryRoute.bookDetail(bookId: book.bookId))
                            }
                        )
                        .listRowInsets(EdgeInsets(top: 0, leading: .cfSpacing16,
                                                  bottom: 0, trailing: .cfSpacing16))
                        .listRowBackground(Color.cfBackground)
                        .contextMenu { bookContextMenu(for: book) }
                    }
                }
            }
        }
        .listStyle(.plain)
        .animation(.default, value: model.filteredBooks.map(\.bookId))
    }

    // MARK: - Category chips

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: .cfSpacing8) {
                // "All" chip
                categoryChip(nil)
                // Saved chip — only while the saved set is actually known.
                if showsSavedFilterChip {
                    savedChip
                }
                ForEach(model.allCategories, id: \.self) { cat in
                    categoryChip(cat)
                }
            }
        }
    }

    private func categoryChip(_ category: String?) -> some View {
        let isSelected = model.selectedCategory == category && !model.showSavedOnly
        let label = category ?? "All"
        return Button {
            model.showSavedOnly = false
            model.selectedCategory = isSelected ? nil : category
        } label: {
            Text(label)
                .font(.cfCaption)
                .padding(.horizontal, .cfSpacing12)
                .padding(.vertical, .cfSpacing8)
                .background(
                    Capsule().fill(isSelected ? Color.cfAccent : Color.cfSecondaryBackground)
                )
                .foregroundStyle(isSelected ? Color.white : Color.cfLabel)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var savedChip: some View {
        Button {
            model.selectedCategory = nil
            model.showSavedOnly.toggle()
        } label: {
            Label("Saved", systemImage: model.showSavedOnly ? "bookmark.fill" : "bookmark")
                .font(.cfCaption)
                .padding(.horizontal, .cfSpacing12)
                .padding(.vertical, .cfSpacing8)
                .background(
                    Capsule()
                        .fill(model.showSavedOnly ? Color.cfAccent : Color.cfSecondaryBackground)
                )
                .foregroundStyle(model.showSavedOnly ? Color.white : Color.cfLabel)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(model.showSavedOnly ? .isSelected : [])
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .navigationBarLeading) {
            Button {
                router.push(LibraryRoute.globalSearch)
            } label: {
                Image(systemName: "magnifyingglass")
                    .accessibilityLabel("Global search: books and chapters")
            }
        }
        #else
        ToolbarItem(placement: .automatic) {
            Button {
                router.push(LibraryRoute.globalSearch)
            } label: {
                Image(systemName: "magnifyingglass")
                    .accessibilityLabel("Global search: books and chapters")
            }
        }
        #endif
        ToolbarItem(placement: .automatic) {
            if model.loadState == .loading {
                ProgressView()
                    .scaleEffect(0.8)
                    .accessibilityLabel("Loading")
            }
        }
    }

    // MARK: - Saved-lane error (fault isolation — AGENTS §15)

    /// A lane-scoped treatment: it names the lane, says plainly that the saved
    /// books could not be read, and retries ONLY that lane. It never replaces
    /// the catalog, which is a different lane and still valid.
    private var savedLaneErrorRow: some View {
        HStack(alignment: .center, spacing: .cfSpacing8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.cf(.subhead))
                .foregroundStyle(Color.cfStateDanger)
                .accessibilityHidden(true)
            Text("We couldn't load your saved books.")
                .cfTextStyle(.subhead)
                .foregroundStyle(Color.cfContentSecondary)
            Spacer(minLength: .cfSpacing8)
            Button("Try Again") { Task { await model.retrySaved() } }
                .buttonStyle(.bordered)
                .tint(Color.cfAccent)
                .controlSize(.small)
        }
    }

    // MARK: - Empty filter result

    /// The empty state for the current filter combination.
    ///
    /// The saved filter is not a search, so it does not borrow search copy: an
    /// account with a confirmed-but-empty saved set is told what saving does,
    /// not to check its spelling. (The unknown-set case never reaches here —
    /// the chip is withdrawn and the filter is inert while the set is unknown.)
    @ViewBuilder
    private var emptyFilterResult: some View {
        if model.isSavedFilterActive && model.searchQuery.isEmpty {
            ContentUnavailableView {
                Label("No Saved Books", systemImage: "bookmark")
            } description: {
                Text("Books you save are kept here for later.")
            }
            .frame(maxWidth: .infinity)
            .padding(.top, .cfSpacing40)
        } else {
            ContentUnavailableView.search(text: model.searchQuery.isEmpty
                ? (model.selectedCategory ?? "books")
                : model.searchQuery)
            .frame(maxWidth: .infinity)
            .padding(.top, .cfSpacing40)
        }
    }

    // MARK: - Error

    private func errorView(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't Load", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await model.fetch() } }
                .buttonStyle(.borderedProminent)
                .tint(.cfAccent)
        }
    }

    // MARK: - Context menu

    @ViewBuilder
    private func bookContextMenu(for book: BookCatalogItem) -> some View {
        let isSaved = model.savedBookIds.contains(book.bookId)

        // Same gate as the row bookmark: a menu item that cannot act is not
        // offered at all.
        if let save = saveAction(for: book.bookId) {
            Button(action: save) {
                Label(isSaved ? "Remove from Saved" : "Save",
                      systemImage: isSaved ? "bookmark.slash" : "bookmark")
            }
        }

        Button {
            router.push(LibraryRoute.bookDetail(bookId: book.bookId))
        } label: {
            Label("Start Reading", systemImage: "book")
        }

        Button {
            #if canImport(UIKit)
            let text = "\(book.title) by \(book.author)"
            let av = UIActivityViewController(activityItems: [text], applicationActivities: nil)
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
               let root = scene.windows.first?.rootViewController {
                root.present(av, animated: true)
            }
            #endif
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
    }

}

// MARK: - Previews

#if DEBUG
#Preview("Library — loaded") {
    LibraryView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.library."),
        store: KeyValueStore(keyPrefix: "preview.library.")
    )
}

#Preview("Library — empty catalog") {
    LibraryView(
        repository: PreviewData.emptyRepo,
        bookDetailRepository: PreviewData.bookDetailFreeLocked,
        preferences: AppPreferences(keyPrefix: "preview.library."),
        store: KeyValueStore(keyPrefix: "preview.library.")
    )
}

#Preview("Library — error") {
    LibraryView(
        repository: PreviewData.errorRepo,
        bookDetailRepository: PreviewData.bookDetailFreeLocked,
        preferences: AppPreferences(keyPrefix: "preview.library."),
        store: KeyValueStore(keyPrefix: "preview.library.")
    )
}

#Preview("Library — dark mode") {
    LibraryView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.library."),
        store: KeyValueStore(keyPrefix: "preview.library.")
    )
        .preferredColorScheme(.dark)
}

#Preview("Library — XXL text") {
    LibraryView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.library."),
        store: KeyValueStore(keyPrefix: "preview.library.")
    )
        .dynamicTypeSize(.accessibility3)
}
#endif
