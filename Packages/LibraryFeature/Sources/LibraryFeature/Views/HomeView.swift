import SwiftUI
import Models
import DesignSystem
import CoreKit
import AIFeature
import Persistence
#if canImport(UIKit)
import UIKit
#endif

/// The Home tab, structured Today-first (CF-050): the next meaningful action —
/// Continue Reading — leads the screen, followed by Your Library (saved books)
/// and Discover (catalog grouped by category). Section order is driven by
/// ``HomeModel/orderedSections`` so the Today-first hierarchy is testable and
/// empty lanes never lead.
public struct HomeView: View {

    @State private var model: HomeModel
    @State private var router = Router()
    @State private var saveHapticTick = 0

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
    /// Called when a guest taps a gated action (save, etc.). Triggers the auth gate.
    private let onRequireAuth: (() -> Void)?
    /// Called when a guest taps "Sign in to Read" on a book detail screen.
    private let onSignInRequired: ((String, VariantFamily) -> Void)?
    /// Called when the user taps the bell icon to open the notification inbox.
    private let onShowNotificationInbox: (() -> Void)?

    public init(
        repository: any LibraryRepository,
        bookDetailRepository: any BookDetailRepository,
        aiRepository: (any AIRepository)? = nil,
        preferences: AppPreferences,
        store: KeyValueStore,
        downloadManager: DownloadManager? = nil,
        accountID: String? = nil,
        isGuest: Bool = false,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        onOpenReader: ((String, Int, VariantFamily) -> Void)? = nil,
        onShowPaywall: (() -> Void)? = nil,
        onRequireAuth: (() -> Void)? = nil,
        onSignInRequired: ((String, VariantFamily) -> Void)? = nil,
        onShowNotificationInbox: (() -> Void)? = nil
    ) {
        _model = State(initialValue: HomeModel(
            repository: repository,
            isGuest: isGuest,
            // ONE saved-books owner for this composition: the shelves and every
            // Book Detail pushed from them read and write the same object.
            savedBooks: SavedBooksStore(repository: repository, workPermit: workPermit)
        ))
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
        self.onShowNotificationInbox = onShowNotificationInbox
    }

    public var body: some View {
        NavigationStack(path: $router.path) {
            content
                .navigationTitle("Home")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
                .refreshable { await model.fetch() }
                .cfHaptic(.bookmarkPlaced, trigger: saveHapticTick)
                .toolbar { searchToolbarItem }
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
                            onOpenBook: { bookId in
                                router.push(LibraryRoute.bookDetail(bookId: bookId))
                            },
                            onOpenChapter: { bookId, _ in
                                router.push(LibraryRoute.bookDetail(bookId: bookId))
                            }
                        )
                    case .categoryDetail(let category):
                        CategoryDetailView(
                            category: category,
                            books: model.books.filter { $0.categories.contains(category) },
                            savedBookIds: model.savedBookIds,
                            savedBooks: model.savedBooksStore,
                            progressItems: model.progressItems,
                            bookDetailRepository: bookDetailRepository,
                            aiRepository: aiRepository,
                            preferences: preferences,
                            store: store,
                            downloadManager: downloadManager,
                            accountID: accountID,
                            isGuest: isGuest,
                            workPermit: workPermit,
                            onToggleSaved: { bookId in
                                guard !isGuest else { onRequireAuth?(); return }
                                saveHapticTick &+= 1
                                Task { await model.toggleSaved(bookId: bookId) }
                            },
                            onOpenReader: onOpenReader,
                            onShowPaywall: onShowPaywall,
                            onSignInRequired: onSignInRequired
                        )
                    }
                }
        }
        .task { await model.fetch() }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var searchToolbarItem: some ToolbarContent {
        #if os(iOS)
        if let onShowNotificationInbox {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    onShowNotificationInbox()
                } label: {
                    Image(systemName: "bell")
                        .accessibilityLabel("Open notification inbox")
                }
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Button {
                router.push(LibraryRoute.globalSearch)
            } label: {
                Image(systemName: "magnifyingglass")
                    .accessibilityLabel("Search books and chapters")
            }
        }
        #else
        ToolbarItem(placement: .automatic) {
            Button {
                router.push(LibraryRoute.globalSearch)
            } label: {
                Image(systemName: "magnifyingglass")
                    .accessibilityLabel("Search books and chapters")
            }
        }
        #endif
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.loadState {
        case .idle:
            BookListSkeleton()
                .padding(.top, Space.xs)
        case .loading where model.books.isEmpty:
            BookListSkeleton()
                .padding(.top, Space.xs)
        case .error(let msg):
            errorView(msg)
        default:
            if model.isContentEmpty {
                emptyView
            } else {
                loadedScrollView
            }
        }
    }

    private var loadedScrollView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.xxl) {
                if model.isShowingCachedContentOffline {
                    OfflineBannerView(isOffline: true)
                        .padding(.horizontal, Space.md)
                }
                // Private-lane fault isolation (WP-DISCOVER-01): a failed private
                // lane shows its OWN inline error + retry here without blanking the
                // public catalog below. The row is gated on the lane having NO
                // cached content to fall back on (`shouldShow…Error`), so a
                // refresh that fails over still-visible cards never renders a
                // false-failure message above the very content it claims failed.
                if model.shouldShowProgressError {
                    laneErrorRow(
                        title: "Continue Reading",
                        message: "We couldn't load where you left off.",
                        retry: { Task { await model.retryProgress() } }
                    )
                }
                if model.shouldShowSavedError {
                    laneErrorRow(
                        title: "Your Library",
                        message: "We couldn't load your saved books.",
                        retry: { Task { await model.retrySaved() } }
                    )
                }
                // Today-first: lanes render in the model's ordered, actionable order.
                ForEach(model.orderedSections, id: \.self) { section in
                    switch section {
                    case .today: continueReadingSection
                    case .saved: savedBooksSection
                    case .discover: discoverSection
                    }
                }
            }
            .padding(.bottom, Space.xxl)
        }
    }

    // MARK: - Inline private-lane error (fault isolation — spec §State treatments)

    /// A compact, lane-scoped error treatment: it names the lane, explains the
    /// failure in human copy, and offers a retry that reloads ONLY that lane —
    /// the public catalog and healthy siblings are never disturbed.
    private func laneErrorRow(
        title: String,
        message: String,
        retry: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            sectionHeader(title)
            HStack(alignment: .center, spacing: Space.sm) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.cf(.subhead))
                    .foregroundStyle(Color.cfStateDanger)
                    .accessibilityHidden(true)
                Text(message)
                    .cfTextStyle(.subhead)
                    .foregroundStyle(Color.cfContentSecondary)
                Spacer(minLength: Space.sm)
                Button("Try Again", action: retry)
                    .buttonStyle(.bordered)
                    .tint(Color.cfAccent)
                    .controlSize(.small)
            }
            .padding(.horizontal, Space.md)
        }
        .padding(.top, Space.md)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title). \(message)")
        .accessibilityHint("Double tap Try Again to reload just this section.")
    }

    // MARK: - Continue Reading (Today)

    private var continueReadingSection: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            sectionHeader("Continue Reading")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Space.sm) {
                    ForEach(model.continueReadingBooks, id: \.book.bookId) { pair in
                        ContinueReadingCard(book: pair.book, progress: pair.progress) {
                            router.push(LibraryRoute.bookDetail(bookId: pair.book.bookId))
                        }
                    }
                }
                .padding(.horizontal, Space.md)
            }
        }
        .padding(.top, Space.md)
    }

    // MARK: - Your Library

    private var savedBooksSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("Your Library")
                .padding(.horizontal, Space.md)
            Divider().padding(.leading, Space.md)
            ForEach(model.savedBooks) { book in
                BookCardView(
                    book: book,
                    progress: progressItem(for: book.bookId),
                    isSaved: true,
                    onSave: {
                        guard !isGuest else { onRequireAuth?(); return }
                        saveHapticTick &+= 1
                        Task { await model.toggleSaved(bookId: book.bookId) }
                    },
                    onTap: { router.push(LibraryRoute.bookDetail(bookId: book.bookId)) }
                )
                .padding(.horizontal, Space.md)
                .contextMenu {
                    savedContextMenu(for: book)
                }
                Divider().padding(.leading, Self.rowDividerInset)
            }
        }
    }

    // MARK: - Discover

    private var discoverSection: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            sectionHeader("Discover")
                .padding(.horizontal, Space.md)
            ForEach(model.booksByCategory, id: \.category) { group in
                categorySection(group.category, books: group.books)
            }
        }
    }

    private func categorySection(_ category: String, books: [BookCatalogItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(category)
                .cfTextStyle(.title)
                .foregroundStyle(Color.cfContentPrimary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, Space.md)
                .padding(.bottom, Space.xs)
            Divider().padding(.leading, Space.md)
            ForEach(books) { book in
                BookCardView(
                    book: book,
                    isSaved: model.savedBookIds.contains(book.bookId),
                    onSave: {
                        guard !isGuest else { onRequireAuth?(); return }
                        saveHapticTick &+= 1
                        Task { await model.toggleSaved(bookId: book.bookId) }
                    },
                    onTap: { router.push(LibraryRoute.bookDetail(bookId: book.bookId)) }
                )
                .padding(.horizontal, Space.md)
                .contextMenu { savedContextMenu(for: book) }
                Divider().padding(.leading, Self.rowDividerInset)
            }
        }
    }

    // MARK: - Empty (designed — spec §State treatments)

    private var emptyView: some View {
        CFEmptyState(
            systemImage: "books.vertical",
            title: "Your library is empty",
            description: "Start a book and it'll show up here to continue anytime.",
            actionLabel: "Browse the library"
        ) {
            router.push(LibraryRoute.globalSearch)
        }
    }

    // MARK: - Error (human copy + retry, codes behind disclosure — spec §State)

    private func errorView(_ message: String) -> some View {
        CFErrorState(
            title: "Couldn't load Home",
            message: "We couldn't load your library just now. Check your connection and try again.",
            detail: message,
            retry: { Task { await model.fetch() } }
        )
    }

    // MARK: - Helpers

    /// Divider inset that clears the row artwork so separators start at the text.
    private static let rowDividerInset: CGFloat = 80

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .cfTextStyle(.titleXL)
            .foregroundStyle(Color.cfContentPrimary)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, Space.md)
    }

    private func progressItem(for bookId: String) -> ProgressOverviewItem? {
        model.progressItems.first { $0.bookId == bookId }
    }

    @ViewBuilder
    private func savedContextMenu(for book: BookCatalogItem) -> some View {
        let isSaved = model.savedBookIds.contains(book.bookId)
        Button {
            saveHapticTick &+= 1
            Task { await model.toggleSaved(bookId: book.bookId) }
        } label: {
            Label(isSaved ? "Remove from Saved" : "Save",
                  systemImage: isSaved ? "bookmark.slash" : "bookmark")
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
#Preview("Home — loaded") {
    HomeView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.home."),
        store: KeyValueStore(keyPrefix: "preview.home.")
    )
}

#Preview("Home — empty") {
    HomeView(
        repository: PreviewData.emptyRepo,
        bookDetailRepository: PreviewData.bookDetailFreeLocked,
        preferences: AppPreferences(keyPrefix: "preview.home."),
        store: KeyValueStore(keyPrefix: "preview.home.")
    )
}

#Preview("Home — error") {
    HomeView(
        repository: PreviewData.errorRepo,
        bookDetailRepository: PreviewData.bookDetailFreeLocked,
        preferences: AppPreferences(keyPrefix: "preview.home."),
        store: KeyValueStore(keyPrefix: "preview.home.")
    )
}

#Preview("Home — dark mode") {
    HomeView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.home."),
        store: KeyValueStore(keyPrefix: "preview.home.")
    )
        .preferredColorScheme(.dark)
}

#Preview("Home — XXL text") {
    HomeView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.home."),
        store: KeyValueStore(keyPrefix: "preview.home.")
    )
        .dynamicTypeSize(.accessibility3)
}
#endif
