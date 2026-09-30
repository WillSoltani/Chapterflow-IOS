import SwiftUI
import Models
import DesignSystem
import CoreKit
import AIFeature
import Persistence
#if canImport(UIKit)
import UIKit
#endif

/// The Discover tab: an artwork-forward "For You" editorial grid leads, followed
/// by curated shelves, Journeys / Events entry points, and a category browser —
/// all routing into ``BookDetailView`` and conforming to `DESIGN_LANGUAGE_SPEC`.
///
/// Journeys and Events are future features; pass closures from AppFeature when
/// those screens are ready (P5.6 / P5.7). Until then the banners are displayed
/// but the closures may be nil (tapping is a no-op).
public struct DiscoverView: View {

    @State private var model: DiscoverModel
    @State private var router = Router()
    @State private var saveHapticTick = 0

    private let bookDetailRepository: any BookDetailRepository
    private let aiRepository: (any AIRepository)?
    private let preferences: AppPreferences
    private let store: KeyValueStore
    private let downloadManager: DownloadManager?
    private let accountID: String?
    private let workPermit: SessionWorkPermit
    private let onOpenReader: ((String, Int, VariantFamily) -> Void)?
    private let onShowPaywall: (() -> Void)?
    private let onShowJourneys: (() -> Void)?
    private let onShowEvents: (() -> Void)?

    /// - Parameter savedBooks: the saved-books owner this stack and every Book
    ///   Detail it pushes read and write. Omit it and this screen owns a private
    ///   store — convergence is then guaranteed within THIS navigation stack;
    ///   pass one shared instance to hoist a single owner across tabs.
    /// - Parameter isGuest: when `true`, the private saved lane is skipped
    ///   entirely (absent, not errored) so a signed-out Discover renders the
    ///   public catalog fully and never surfaces `savedLaneErrorRow` to a guest
    ///   (D2-GUEST-SCOPE). Forwarded to ``DiscoverModel`` — this is the view
    ///   choke point that owns whether the guest flag reaches the model, mirroring
    ///   ``HomeView``.
    public init(
        repository: any LibraryRepository,
        bookDetailRepository: any BookDetailRepository,
        aiRepository: (any AIRepository)? = nil,
        preferences: AppPreferences,
        store: KeyValueStore,
        downloadManager: DownloadManager? = nil,
        accountID: String? = nil,
        isGuest: Bool = false,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        userInterests: [String] = [],
        savedBooks: SavedBooksStore? = nil,
        onOpenReader: ((String, Int, VariantFamily) -> Void)? = nil,
        onShowPaywall: (() -> Void)? = nil,
        onShowJourneys: (() -> Void)? = nil,
        onShowEvents: (() -> Void)? = nil
    ) {
        _model = State(initialValue: DiscoverModel(
            repository: repository,
            userInterests: userInterests,
            isGuest: isGuest,
            savedBooks: savedBooks
                ?? SavedBooksStore(repository: repository, workPermit: workPermit)
        ))
        self.bookDetailRepository = bookDetailRepository
        self.aiRepository = aiRepository
        self.preferences = preferences
        self.store = store
        self.downloadManager = downloadManager
        self.accountID = accountID
        self.workPermit = workPermit
        self.onOpenReader = onOpenReader
        self.onShowPaywall = onShowPaywall
        self.onShowJourneys = onShowJourneys
        self.onShowEvents = onShowEvents
    }

    /// Deterministic render-guard seam for an already-fetched model.
    init(model: DiscoverModel, bookDetailRepository: any BookDetailRepository) {
        _model = State(initialValue: model)
        self.bookDetailRepository = bookDetailRepository
        self.aiRepository = nil
        self.preferences = AppPreferences()
        self.store = KeyValueStore()
        self.downloadManager = nil
        self.accountID = nil
        self.workPermit = SessionWorkPermit()
        self.onOpenReader = nil
        self.onShowPaywall = nil
        self.onShowJourneys = nil
        self.onShowEvents = nil
    }

    #if DEBUG
    /// Test-only accessor exposing the view's owned model so a view-level test can
    /// prove the public `init` forwards guest scope to it (the choke point).
    var testModel: DiscoverModel { model }
    #endif

    // MARK: - Body

    public var body: some View {
        NavigationStack(path: $router.path) {
            content
                .navigationTitle("Discover")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
                .refreshable { await model.refresh() }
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
                            workPermit: workPermit,
                            onOpenReader: onOpenReader,
                            onShowPaywall: onShowPaywall
                        )
                    case .globalSearch:
                        EmptyView()
                    case .categoryDetail(let category):
                        categoryDetailView(for: category)
                    case .notebook:
                        // Only the Library tab pushes the notebook; it owns the one
                        // NotebookModel, so this stack has nothing to render.
                        EmptyView()
                    }
                }
        }
        .task { await model.fetch() }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.loadState {
        case .idle, .loading where model.books.isEmpty:
            discoverSkeleton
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
                    offlineBanner
                }
                if model.catalogRefreshFailed {
                    CatalogRefreshFailedNotice().padding(.horizontal, Space.md)
                }

                // A save that did not settle answers the reader's own tap, so it
                // leads: the bookmark has already rolled back to server truth by
                // the time this appears, and this is what says why.
                saveFailureNotice

                // Private saved-lane fault isolation (WP-DISCOVER-01): a failed
                // saved lane shows its own inline retry without blanking the
                // public shelves below. Gated on the lane having no retained saved
                // state (`shouldShowSavedError`), so a refresh that fails while the
                // shelf cards already show correct bookmarks never renders a
                // false-failure message contradicting them.
                if model.shouldShowSavedError {
                    savedLaneErrorRow
                }

                // Lead: artwork-forward "For You" editorial grid (CF-050).
                if !model.forYouBooks.isEmpty {
                    VStack(alignment: .leading, spacing: Space.md) {
                        sectionHeader("For You")
                            .padding(.horizontal, Space.md)
                        EditorialShelfGrid(books: model.forYouBooks, onBookTapped: pushBook(_:))
                    }
                }

                // New & Updated shelf
                if !model.newBooks.isEmpty {
                    BookShelfView(
                        title: "New & Updated",
                        books: model.newBooks,
                        savedBookIds: model.savedBookIds,
                        onSeeAll: { router.push(LibraryRoute.categoryDetail(category: "_new")) },
                        onToggleSaved: shelfSaveHandler,
                        onBookTapped: pushBook(_:)
                    )
                }

                // Popular shelf
                if !model.popularBooks.isEmpty {
                    BookShelfView(
                        title: "Popular",
                        books: model.popularBooks,
                        savedBookIds: model.savedBookIds,
                        onToggleSaved: shelfSaveHandler,
                        onBookTapped: pushBook(_:)
                    )
                }

                journeysBanner
                eventsBanner

                if !model.allCategories.isEmpty {
                    categoryBrowser
                }

                ForEach(model.booksByCategory.prefix(4), id: \.category) { group in
                    BookShelfView(
                        title: group.category,
                        books: group.books,
                        savedBookIds: model.savedBookIds,
                        onSeeAll: {
                            router.push(LibraryRoute.categoryDetail(category: group.category))
                        },
                        onToggleSaved: shelfSaveHandler,
                        onBookTapped: pushBook(_:)
                    )
                }
            }
            .padding(.top, Space.xs)
            .padding(.bottom, Space.xxl)
        }
    }

    // MARK: - Section header (titleXL ramp — spec §Typography)

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .cfTextStyle(.titleXL)
            .foregroundStyle(Color.cfContentPrimary)
            .accessibilityAddTraits(.isHeader)
    }

    private var offlineBanner: some View {
        OfflineBannerView(isOffline: true)
            .padding(.horizontal, Space.md)
    }

    /// Compact inline error for the private saved lane — retry reloads ONLY the
    /// saved lane, leaving the public shelves untouched.
    private var savedLaneErrorRow: some View {
        HStack(alignment: .center, spacing: Space.sm) {
            Image(systemName: "exclamationmark.triangle")
                .font(.cf(.subhead))
                .foregroundStyle(Color.cfStateDanger)
                .accessibilityHidden(true)
            Text("We couldn't load your saved books.")
                .cfTextStyle(.subhead)
                .foregroundStyle(Color.cfContentSecondary)
            Spacer(minLength: Space.sm)
            Button("Try Again") { Task { await model.retrySaved() } }
                .buttonStyle(.bordered)
                .tint(Color.cfAccent)
                .controlSize(.small)
        }
        .padding(.horizontal, Space.md)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Your saved books couldn't load.")
        .accessibilityHint("Double tap Try Again to reload just your saved books.")
    }

    // MARK: - Journeys / Events banners (accent-only — no decorative colours)

    private var journeysBanner: some View {
        Button {
            onShowJourneys?()
        } label: {
            promoBanner(
                icon: "map.fill",
                title: "Reading Journeys",
                subtitle: "Curated paths through interconnected books",
                badge: "Coming Soon"
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Space.md)
        .accessibilityLabel("Reading Journeys — curated paths through interconnected books")
    }

    private var eventsBanner: some View {
        Button {
            onShowEvents?()
        } label: {
            promoBanner(
                icon: "star.fill",
                title: "Reading Events",
                subtitle: "Join community challenges and group reads",
                badge: "Coming Soon"
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Space.md)
        .accessibilityLabel("Reading Events — join community challenges and group reads")
    }

    private func promoBanner(
        icon: String,
        title: String,
        subtitle: String,
        badge: String?
    ) -> some View {
        HStack(spacing: Space.md) {
            ZStack {
                RoundedRectangle(cornerRadius: CFCornerRadius.control, style: .continuous)
                    .fill(Color.cfAccent.opacity(0.12))
                    .frame(width: .cfIconLarge + Space.xs, height: .cfIconLarge + Space.xs)
                Image(systemName: icon)
                    .font(.cf(.title))
                    .foregroundStyle(Color.cfAccent)
            }

            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.xs) {
                    Text(title)
                        .cfTextStyle(.headline)
                        .foregroundStyle(Color.cfContentPrimary)

                    if let badge {
                        Text(badge)
                            .cfTextStyle(.caption)
                            .foregroundStyle(Color.cfContentSecondary)
                            .padding(.horizontal, Space.xs)
                            .padding(.vertical, Space.xxs / 2)
                            .background(Capsule().fill(Color.cfSecondaryFill))
                    }
                }

                Text(subtitle)
                    .cfTextStyle(.subhead)
                    .foregroundStyle(Color.cfContentSecondary)
                    .lineLimit(2)
            }

            Spacer()

            Image(systemName: "chevron.right")
                .cfTextStyle(.subhead)
                .foregroundStyle(Color.cfContentTertiary)
        }
        .padding(Space.md)
        .background(Color.cfSurfaceSecondary, in: RoundedRectangle(cornerRadius: CFCornerRadius.card, style: .continuous))
    }

    // MARK: - Category browser

    private var categoryBrowser: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            sectionHeader("Browse by Category")
                .padding(.horizontal, Space.md)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Space.xs) {
                    ForEach(model.allCategories, id: \.self) { category in
                        categoryChip(category)
                    }
                }
                .padding(.horizontal, Space.md)
            }
        }
    }

    private func categoryChip(_ category: String) -> some View {
        Button {
            router.push(LibraryRoute.categoryDetail(category: category))
        } label: {
            Text(category)
                .cfTextStyle(.subhead)
                .foregroundStyle(Color.cfContentPrimary)
                .padding(.horizontal, Space.md)
                .padding(.vertical, Space.xs)
                .background(Capsule().fill(Color.cfSurfaceSecondary))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Browse \(category) books")
    }

    // MARK: - Category detail factory

    /// The category screen this stack pushes.
    ///
    /// Internal and concretely typed so a test can prove what the pushed screen
    /// is actually handed — above all the failed-save notice, which this screen's
    /// own copy cannot show once it is behind that one.
    func categoryDetailView(for category: String) -> CategoryDetailView {
        let booksInCategory: [BookCatalogItem]
        if category == "_new" {
            booksInCategory = model.newBooks
        } else {
            booksInCategory = model.books.filter { $0.categories.contains(category) }
        }
        let title = category == "_new" ? "New & Updated" : category
        return CategoryDetailView(
            category: title,
            books: booksInCategory,
            savedBookIds: model.savedBookIds,
            savedBooks: model.savedBooksStore,
            bookDetailRepository: bookDetailRepository,
            aiRepository: aiRepository,
            preferences: preferences,
            store: store,
            downloadManager: downloadManager,
            accountID: accountID,
            workPermit: workPermit,
            saveFailure: model.saveFailure,
            onToggleSaved: shelfSaveHandler,
            // Unconditional: the notice must never promise a retry it cannot run,
            // even in the states where the bookmark itself is withdrawn.
            onRetrySave: { toggleSaved($0) },
            onOpenReader: onOpenReader,
            onShowPaywall: onShowPaywall
        )
    }

    // MARK: - Skeleton (mirrors the final shelf layout — spec §State treatments)

    private var discoverSkeleton: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.xxl) {
                ForEach(0..<3, id: \.self) { _ in
                    BookShelfSkeleton()
                }
            }
            .padding(.top, Space.xs)
        }
    }

    // MARK: - Empty (designed — spec §State treatments)

    private var emptyView: some View {
        CFEmptyState(
            systemImage: "books.vertical",
            title: "Nothing to discover yet",
            description: "New books appear here as they're published.",
            actionLabel: "Reload"
        ) {
            Task { await model.fetch() }
        }
    }

    // MARK: - Error (human copy + retry, codes behind disclosure — spec §State)

    private func errorView(_ message: String) -> some View {
        CFErrorState(
            title: "Couldn't load Discover",
            message: "We couldn't load the library just now. Check your connection and try again.",
            detail: message,
            retry: { Task { await model.fetch() } }
        )
    }

    // MARK: - Helpers

    /// Whether a shelf bookmark can do anything at all: the saved set must have
    /// been confirmed at least once, or the tap has no value to flip and would
    /// produce no flip, no request and no error (AGENTS §3). Discover has no
    /// auth gate to offer a guest, so an unconfirmed lane simply hides the
    /// affordance and leaves `savedLaneErrorRow` as the honest surface.
    var canSaveFromShelf: Bool { model.canToggleSaved }

    /// The bookmark action for one card, or `nil` when no honest control exists.
    func saveAction(for bookId: String) -> (() -> Void)? {
        guard canSaveFromShelf else { return nil }
        return { toggleSaved(bookId) }
    }

    /// The per-shelf bookmark handler handed to child views, `nil` when the
    /// affordance must not be rendered at all.
    private var shelfSaveHandler: ((String) -> Void)? {
        guard canSaveFromShelf else { return nil }
        return { toggleSaved($0) }
    }

    /// Runs the write and answers it honestly: the bookmark flips optimistically
    /// (the model owns that), the confirm haptic waits for the server, and a
    /// write that fails leaves ``DiscoverModel/saveFailure`` for
    /// ``saveFailureNotice`` to render — never a silent snap-back (AGENTS §14
    /// "success follows real success").
    private func toggleSaved(_ bookId: String) {
        Task {
            let outcome = await model.toggleSaved(bookId: bookId)
            if outcome.playsSaveConfirmationHaptic { saveHapticTick &+= 1 }
        }
    }

    /// The failed-save notice, or nothing when no save has failed. Retrying
    /// re-drives the write for that book: the rollback restored the pre-tap
    /// value, so one more toggle asks for exactly what was asked the first time.
    @ViewBuilder
    var saveFailureNotice: some View {
        if let failure = model.saveFailure {
            ShelfSaveFailureNotice(
                failure: failure,
                identifierPrefix: "discover-save-failure"
            ) {
                toggleSaved(failure.bookId)
            }
            .padding(.horizontal, Space.md)
        }
    }

    private func pushBook(_ bookId: String) {
        router.push(LibraryRoute.bookDetail(bookId: bookId))
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Discover — loaded") {
    DiscoverView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.discover."),
        store: KeyValueStore(keyPrefix: "preview.discover."),
        userInterests: ["Productivity", "Psychology"]
    )
}

#Preview("Discover — no interests (popular fallback)") {
    DiscoverView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.discover."),
        store: KeyValueStore(keyPrefix: "preview.discover."),
        userInterests: []
    )
}

#Preview("Discover — skeleton", traits: .sizeThatFitsLayout) {
    ScrollView {
        LazyVStack(alignment: .leading, spacing: .cfSpacing32) {
            ForEach(0..<3, id: \.self) { _ in
                BookShelfSkeleton()
            }
        }
        .padding(.vertical, .cfSpacing8)
    }
}

#Preview("Discover — error") {
    DiscoverView(
        repository: PreviewData.errorRepo,
        bookDetailRepository: PreviewData.bookDetailFreeLocked,
        preferences: AppPreferences(keyPrefix: "preview.discover."),
        store: KeyValueStore(keyPrefix: "preview.discover.")
    )
}

#Preview("Discover — dark mode") {
    DiscoverView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.discover."),
        store: KeyValueStore(keyPrefix: "preview.discover."),
        userInterests: ["Productivity"]
    )
    .preferredColorScheme(.dark)
}

#Preview("Discover — XXL text") {
    DiscoverView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "preview.discover."),
        store: KeyValueStore(keyPrefix: "preview.discover."),
        userInterests: ["Productivity"]
    )
    .dynamicTypeSize(.accessibility3)
}
#endif
