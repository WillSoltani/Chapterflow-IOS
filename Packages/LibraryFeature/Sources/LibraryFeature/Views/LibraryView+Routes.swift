import SwiftUI
import CoreKit
import Models
import DesignSystem
import EngagementFeature

// Everything the Library tab can navigate *out* to: the controls that push a
// route and the destinations those routes resolve to, kept in one file so a
// route can never be pushable without being resolvable (or the reverse — a
// destination nothing can reach, AGENTS §3).

extension LibraryView {

    // MARK: - The notebook entry point

    /// The route the toolbar's notebook control pushes, or `nil` when there is no
    /// account to own a notebook — in which case the control is not drawn at all
    /// rather than drawn inert (AGENTS §3).
    ///
    /// One value drives both the button and the test, so the control can never
    /// push a route this screen does not resolve.
    var notebookEntryRoute: LibraryRoute? {
        notebookModel == nil ? nil : .notebook
    }

    // MARK: - Destinations

    /// The screen one pushed route resolves to.
    ///
    /// Internal and concretely reachable from tests so a route can be proven to
    /// land on a real screen rather than on nothing.
    @ViewBuilder
    func destinationView(for route: LibraryRoute) -> some View {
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
                // No `onOpenChapter`: `LibraryRoute` carries no chapter, so a
                // chapter hit opens the book and the row says exactly that
                // rather than promising a destination this route cannot reach.
                onOpenBook: { bookId in
                    router.push(LibraryRoute.bookDetail(bookId: bookId))
                }
            )
        case .categoryDetail(let category):
            categoryDetailView(for: category)
        case .notebook:
            notebookDestination()
        case .discover:
            // Discover is Home's; nothing on this stack pushes it.
            DiscoverRouteNotOfferedHere()
        }
    }

    /// The notebook screen this tab pushes, or `nil` when there is no account to
    /// own a notebook.
    ///
    /// Concretely typed (not `some View`) so a test can prove the route lands on
    /// the real screen rather than on something that merely renders.
    func notebookDestination() -> NotebookView? {
        guard let notebookModel else { return nil }
        return NotebookView(
            model: notebookModel,
            // "Open Source Chapter" is handed through only when this tab was
            // given a reader to open; otherwise the sheet withdraws the control
            // instead of drawing one that does nothing.
            onNavigateToChapter: onOpenReader.map { openReader in
                { (entry: (bookId: String, chapterNumber: Int)) in
                    // A notebook entry carries no manifest, so the reader opens
                    // on the same default the chapter deep link uses.
                    openReader(entry.bookId, entry.chapterNumber, .emh)
                }
            }
        )
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    var toolbarContent: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .navigationBarLeading) {
            searchButton
        }
        #else
        ToolbarItem(placement: .automatic) {
            searchButton
        }
        #endif
        ToolbarItem(placement: .automatic) {
            if let route = notebookEntryRoute {
                notebookButton(route)
            }
        }
        ToolbarItem(placement: .automatic) {
            if model.loadState == .loading {
                ProgressView()
                    .scaleEffect(0.8)
                    .accessibilityLabel("Loading")
            }
        }
    }

    private func notebookButton(_ route: LibraryRoute) -> some View {
        Button {
            router.push(route)
        } label: {
            Image(systemName: "book.closed")
                .accessibilityLabel("Notebook: your notes, highlights and bookmarks")
        }
    }

    private var searchButton: some View {
        Button {
            router.push(LibraryRoute.globalSearch)
        } label: {
            Image(systemName: "magnifyingglass")
                .accessibilityLabel("Global search: books and chapters")
        }
    }
}
