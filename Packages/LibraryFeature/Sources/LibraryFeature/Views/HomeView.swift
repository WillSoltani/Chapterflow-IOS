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

    @State var model: HomeModel
    @State var router = Router()
    @State private var saveHapticTick = 0

    let repository: any LibraryRepository
    let bookDetailRepository: any BookDetailRepository
    let aiRepository: (any AIRepository)?
    let preferences: AppPreferences
    let store: KeyValueStore
    let downloadManager: DownloadManager?
    let accountID: String?
    let isGuest: Bool
    private let analytics: any AnalyticsClient
    let workPermit: SessionWorkPermit
    let onOpenReader: ((String, Int, VariantFamily) -> Void)?
    let onShowPaywall: (() -> Void)?
    /// Called when a guest taps a gated action (save, etc.). Triggers the auth gate.
    private let onRequireAuth: (() -> Void)?
    /// Called when a guest taps "Sign in to Read" on a book detail screen.
    let onSignInRequired: ((String, VariantFamily) -> Void)?
    /// Called when the user taps the bell icon to open the notification inbox.
    private let onShowNotificationInbox: (() -> Void)?
    /// What Discover's banners open (CL-112), from the session scope; `nil` for a guest.
    let discoverBanners: DiscoverBanners?

    /// - Parameter savedBooks: the saved-books owner this tab and every Book
    ///   Detail it pushes read and write. Omit it and the tab owns a private
    ///   store — the guarantee is then convergence within THIS navigation stack,
    ///   and other tabs converge when their own `.task` re-reads the lane. Pass
    ///   one shared instance from the app composition to hoist a single owner
    ///   across tabs.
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
        savedBooks: SavedBooksStore? = nil,
        onOpenReader: ((String, Int, VariantFamily) -> Void)? = nil,
        onShowPaywall: (() -> Void)? = nil,
        onRequireAuth: (() -> Void)? = nil,
        onSignInRequired: ((String, VariantFamily) -> Void)? = nil,
        onShowNotificationInbox: (() -> Void)? = nil,
        today: HomeTodayInputs? = nil,
        discoverBanners: DiscoverBanners? = nil
    ) {
        _model = State(initialValue: HomeModel(
            repository: repository,
            isGuest: isGuest,
            savedBooks: savedBooks
                ?? SavedBooksStore(repository: repository, workPermit: workPermit),
            today: today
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
        self.discoverBanners = isGuest ? nil : discoverBanners
    }

    #if DEBUG
    /// Test-only accessor for the view's owned model, so a view-level test can
    /// prove what this view actually hands to its cards.
    var testModel: HomeModel { model }
    #endif

    // MARK: - Save control wiring

    /// Whether a bookmark on this screen can do anything at all.
    ///
    /// For a guest it is the auth gate that acts, so the control is live exactly
    /// when that gate is wired. For a signed-in reader the saved set must have
    /// been confirmed at least once: until then there is no value to flip, the
    /// write would be refused as `.notLoaded`, and the bookmark would be a
    /// control that produces no flip, no request and no error (AGENTS §3). The
    /// honest surface in that state is the saved lane's own error row + retry.
    var canSaveFromShelf: Bool {
        isGuest ? onRequireAuth != nil : model.canToggleSaved
    }

    /// The bookmark action for one row, or `nil` when no honest control exists —
    /// `BookCardView` / `ShelfCoverCard` then render no bookmark at all.
    func saveAction(for bookId: String) -> (() -> Void)? {
        guard canSaveFromShelf else { return nil }
        return { performSave(bookId) }
    }

    /// The bookmark handler handed to child screens, `nil` when the affordance
    /// must not be rendered at all.
    private var shelfSaveHandler: ((String) -> Void)? {
        guard canSaveFromShelf else { return nil }
        return { performSave($0) }
    }

    /// Runs the write and answers it honestly: the bookmark flips optimistically
    /// (the model owns that), the confirm haptic waits for the server, and a
    /// write that fails leaves ``HomeModel/saveFailure`` for ``saveFailureNotice``
    /// to render — never a silent snap-back (AGENTS §14 "success follows real
    /// success").
    private func performSave(_ bookId: String) {
        guard !isGuest else { onRequireAuth?(); return }
        Task {
            let outcome = await model.toggleSaved(bookId: bookId)
            if outcome.playsSaveConfirmationHaptic { saveHapticTick &+= 1 }
        }
    }

    public var body: some View {
        NavigationStack(path: $router.path) {
            content
                .navigationTitle("Home")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
                .refreshable { await model.refresh() }
                .accessibilityAction(named: Text("Refresh")) { Task { await model.refresh() } }
                .cfHaptic(.bookmarkPlaced, trigger: saveHapticTick)
                .toolbar { searchToolbarItem }
                .toolbar { discoverToolbarItem }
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
                    case .notebook:
                        // Only the Library tab pushes the notebook; it owns the one
                        // NotebookModel, so this stack has nothing to render.
                        EmptyView()
                    case .discover:
                        discoverDestination()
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
            HomeTodayLaneLeading(lane: model.todayLane) { errorView(msg) }
        default:
            if model.isContentEmpty {
                HomeTodayLaneLeading(lane: model.todayLane) { emptyView }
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
                if model.catalogRefreshFailed {
                    CatalogRefreshFailedNotice()
                        .padding(.horizontal, Space.md)
                }
                // A save that did not settle answers the reader's own tap, so it
                // leads: the bookmark has already rolled back to server truth by
                // the time this appears, and this is what says why.
                saveFailureNotice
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
                    case .todayLane: if let lane = model.todayLane { HomeTodayLane(model: lane) }
                    case .today: continueReadingSection
                    case .saved: savedBooksSection
                    case .discover: discoverSection
                    }
                }
            }
            .padding(.bottom, Space.xxl)
        }
    }

    // MARK: - Category detail factory

    /// The category screen this tab pushes.
    ///
    /// Internal and concretely typed so a test can prove what the pushed screen
    /// is actually handed — above all the failed-save notice, which this screen's
    /// own copy cannot show once it is behind that one.
    func categoryDetailView(for category: String) -> CategoryDetailView {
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

    // MARK: - Failed save (same treatment Book Detail uses)

    /// The failed-save notice, or nothing when no save has failed. Retrying
    /// re-drives the write for that book: the rollback restored the pre-tap
    /// value, so one more toggle asks for exactly what was asked the first time.
    @ViewBuilder
    var saveFailureNotice: some View {
        if let failure = model.saveFailure {
            ShelfSaveFailureNotice(
                failure: failure,
                identifierPrefix: "home-save-failure"
            ) {
                performSave(failure.bookId)
            }
            .padding(.horizontal, Space.md)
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
                    onSave: saveAction(for: book.bookId),
                    onTap: { router.push(LibraryRoute.bookDetail(bookId: book.bookId)) }
                )
                .padding(.horizontal, Space.md)
                Divider().padding(.leading, Self.rowDividerInset)
            }
        }
    }

    // MARK: - Discover

    /// Every catalog book, grouped by category, as rows of a LAZY stack (CL-137).
    ///
    /// Each category title and each card row is a direct child of this
    /// `LazyVStack`, so a row is built when it scrolls near the viewport, not
    /// when Discover first appears: the lane used to be one `VStack` of every
    /// card, which the outer lazy stack could only build whole. All books are
    /// still here (no cap), so every one stays reachable from Home.
    /// `HomeViewLazyDiscoverStructureTests` pins this shape.
    private var discoverSection: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            sectionHeader("Discover")
                .padding(.horizontal, Space.md)
            ForEach(model.booksByCategory, id: \.category) { group in
                categoryTitle(group.category)
                ForEach(group.books) { book in
                    discoverRow(book)
                }
            }
        }
    }

    /// A category's title and rule. The top padding reproduces the `Space.xl`
    /// the former `VStack(spacing: Space.xl)` put before each category.
    private func categoryTitle(_ category: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(category)
                .cfTextStyle(.title)
                .foregroundStyle(Color.cfContentPrimary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, Space.md)
                .padding(.bottom, Space.xs)
            Divider().padding(.leading, Space.md)
        }
        .padding(.top, Space.xl)
    }

    private func discoverRow(_ book: BookCatalogItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            BookCardView(
                book: book,
                isSaved: model.savedBookIds.contains(book.bookId),
                onSave: saveAction(for: book.bookId),
                onTap: { router.push(LibraryRoute.bookDetail(bookId: book.bookId)) }
            )
            .padding(.horizontal, Space.md)
            Divider().padding(.leading, Self.rowDividerInset)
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
}

// MARK: - Home's way in (CL-112)

extension HomeView {

    /// The one visible Home control that opens Discover, for readers and
    /// guests alike, on every idiom.
    @ToolbarContentBuilder
    var discoverToolbarItem: some ToolbarContent {
        ToolbarItem(placement: Self.discoverPlacement) {
            Button {
                router.push(LibraryRoute.discover)
            } label: {
                Label("Discover", systemImage: "sparkles")
            }
            .accessibilityIdentifier("home-discover")
        }
    }

    private static var discoverPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .automatic
        #endif
    }

    /// Discover as Home pushes it: built from Home's own dependencies, on Home's
    /// stack, sharing Home's saved-books owner, with the account's stored
    /// interests (`AppPreferences.interestIds`) as its "For You" input.
    func discoverDestination() -> DiscoverView {
        DiscoverView(
            repository: repository,
            bookDetailRepository: bookDetailRepository,
            aiRepository: aiRepository,
            preferences: preferences,
            store: store,
            downloadManager: downloadManager,
            accountID: accountID,
            isGuest: isGuest,
            workPermit: workPermit,
            userInterests: preferences.interestIds,
            savedBooks: model.savedBooksStore,
            router: router,
            banners: discoverBanners,
            onOpenReader: onOpenReader,
            onShowPaywall: onShowPaywall,
            onSignInRequired: onSignInRequired
        )
    }
}

// MARK: - Previews

#if DEBUG
@MainActor
private func homePreview(
    _ repository: any LibraryRepository = PreviewData.loadedRepo,
    detail: any BookDetailRepository = PreviewData.bookDetailInProgress
) -> HomeView {
    HomeView(
        repository: repository,
        bookDetailRepository: detail,
        preferences: AppPreferences(keyPrefix: "preview.home."),
        store: KeyValueStore(keyPrefix: "preview.home.")
    )
}

#Preview("Home — loaded") { homePreview() }

#Preview("Home — empty") { homePreview(PreviewData.emptyRepo, detail: PreviewData.bookDetailFreeLocked) }

#Preview("Home — error") { homePreview(PreviewData.errorRepo, detail: PreviewData.bookDetailFreeLocked) }

#Preview("Home — dark mode") { homePreview().preferredColorScheme(.dark) }

#Preview("Home — XXL text") { homePreview().dynamicTypeSize(.accessibility3) }
#endif
