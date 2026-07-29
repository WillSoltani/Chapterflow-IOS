import SwiftUI
import Models
import DesignSystem
import CoreKit
import Persistence

/// Full-screen global search across book titles, authors, categories, tags,
/// and chapter titles. Reachable from both Home and Library via a toolbar
/// button; selecting a result routes through the caller's typed destination.
///
/// Every designed state is reachable and named (DESIGN_LANGUAGE_SPEC §State
/// treatments):
///
/// | State | Treatment |
/// |---|---|
/// | first use / prompt | recent searches + suggested topics, or a `CFEmptyState` prompt |
/// | loading | `CFSkeleton` rows mirroring the result-row layout |
/// | populated | grouped Books / Chapters sections |
/// | cached + offline | results retained under a quiet `OfflineBannerView` |
/// | cached + transient issue | results retained under an inline issue row with retry |
/// | empty | `CFEmptyState` echoing the query that found nothing |
/// | error | `CFErrorState`; retry re-runs the SAME query |
/// | cancellation | leaving the surface cancels in-flight work |
public struct GlobalSearchView: View {

    @State private var model: SearchModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let onOpenBook: (String) -> Void
    private let onOpenChapter: ((String, Int) -> Void)?

    public init(
        repository: any LibraryRepository,
        kvStore: KeyValueStore = KeyValueStore(),
        onOpenBook: @escaping (String) -> Void,
        onOpenChapter: ((String, Int) -> Void)? = nil
    ) {
        _model = State(initialValue: SearchModel(
            repository: repository,
            kvStore: kvStore
        ))
        self.onOpenBook = onOpenBook
        self.onOpenChapter = onOpenChapter
    }

    /// Preview / render-guard seam: renders a pre-configured model so every
    /// designed state can be reached deterministically.
    init(
        model: SearchModel,
        onOpenBook: @escaping (String) -> Void = { _ in },
        onOpenChapter: ((String, Int) -> Void)? = nil
    ) {
        _model = State(initialValue: model)
        self.onOpenBook = onOpenBook
        self.onOpenChapter = onOpenChapter
    }

    public var body: some View {
        content
            .navigationTitle("Search")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
            #if os(iOS)
            .searchable(
                text: $model.rawQuery,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Books, chapters, authors…"
            )
            #else
            .searchable(text: $model.rawQuery, prompt: "Books, chapters, authors…")
            #endif
            .searchSuggestions {
                suggestionsList
            }
            .onChange(of: model.rawQuery) {
                model.onQueryChanged()
            }
            .onSubmit(of: .search) {
                model.commitSearch(model.rawQuery)
            }
            .task { await model.fetch() }
            // Leaving search stops its work: nothing started here can publish
            // into the next screen or the next account scope.
            .onDisappear { model.cancelInFlightWork() }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if case .error = model.loadState {
            errorState
        } else if !model.isIndexReady {
            loadingSkeleton
        } else {
            resultsList
        }
    }

    // MARK: - Results list

    private var resultsList: some View {
        List {
            statusHeader

            if model.isSearching {
                searchResultSections
            } else {
                idleSections
            }
        }
        .listStyle(.plain)
        .cfAnimation(Motion.quick, value: model.bookResults.map(\.id), reduceMotion: reduceMotion)
        .cfAnimation(Motion.quick, value: model.chapterResults.map(\.id), reduceMotion: reduceMotion)
    }

    /// Offline banner or inline issue row above whatever is still usable —
    /// degraded results are labelled, never silently presented as current and
    /// never replaced by a wall (AGENTS §15).
    @ViewBuilder
    private var statusHeader: some View {
        if model.isShowingCachedResultsOffline {
            OfflineBannerView(isOffline: true)
                .frame(maxWidth: .infinity, alignment: .center)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
        } else if let issue = model.searchIssue {
            issueRow(issue)
        }
    }

    /// Inline issue over retained results. The retry control reports its own
    /// progress and disables itself while running, so a tap is never silent and
    /// repeated taps cannot stack index loads (AGENTS §3, §14).
    private func issueRow(_ issue: UserFacingError) -> some View {
        HStack(alignment: .center, spacing: Space.sm) {
            Image(systemName: "exclamationmark.triangle")
                .cfTextStyle(.subhead)
                .foregroundStyle(Color.cfStateDanger)
                .accessibilityHidden(true)
            Text(issue.message)
                .cfTextStyle(.subhead)
                .foregroundStyle(Color.cfContentSecondary)
            Spacer(minLength: Space.sm)
            retryButton
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(issue.title). \(issue.message)")
        .accessibilityValue(model.isRetrying ? "Retrying" : "")
        .accessibilityHint(
            model.isRetrying
                ? "Retrying the search. Please wait."
                : "Double tap Try Again to search again."
        )
    }

    private var retryButton: some View {
        Button {
            Task { await model.retry() }
        } label: {
            if model.isRetrying {
                HStack(spacing: Space.xxs) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Retrying…")
                }
            } else {
                Text("Try Again")
            }
        }
        .buttonStyle(.bordered)
        .tint(Color.cfAccent)
        .controlSize(.small)
        .disabled(model.isRetrying)
    }

    // MARK: - Idle state (no query)

    @ViewBuilder
    private var idleSections: some View {
        if model.recentSearches.isEmpty && model.suggestedCategories.isEmpty {
            CFEmptyState(
                systemImage: "magnifyingglass",
                title: "Search ChapterFlow",
                description: "Find books, chapters, authors, and topics."
            )
            .frame(maxWidth: .infinity)
            .padding(.top, Space.xxl)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }

        if !model.recentSearches.isEmpty {
            Section {
                ForEach(model.recentSearches, id: \.self) { term in
                    recentSearchRow(term)
                }
            } header: {
                sectionHeader("Recent") {
                    Button("Clear") { model.clearRecentSearches() }
                        .cfTextStyle(.footnote)
                        .foregroundStyle(Color.cfAccent)
                }
            }
        }

        if !model.suggestedCategories.isEmpty {
            Section {
                suggestedChips
                    .listRowInsets(EdgeInsets(
                        top: Space.xs, leading: Space.md,
                        bottom: Space.xs, trailing: Space.md
                    ))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } header: {
                sectionHeader("Browse by Topic") { EmptyView() }
            }
        }
    }

    private func recentSearchRow(_ term: String) -> some View {
        Button {
            model.applyQueryNow(term)
            model.commitSearch(term)
        } label: {
            HStack {
                Image(systemName: "clock")
                    .foregroundStyle(Color.cfContentSecondary)
                    .frame(width: .cfIconSmall)
                Text(term)
                    .cfTextStyle(.body)
                    .foregroundStyle(Color.cfContentPrimary)
                Spacer()
                Button {
                    model.removeRecentSearch(term)
                } label: {
                    Image(systemName: "xmark")
                        .cfTextStyle(.footnote)
                        .foregroundStyle(Color.cfContentTertiary)
                        .frame(width: .cfIconLarge, height: .cfIconLarge)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(term) from recent searches")
            }
            .frame(minHeight: .cfIconLarge)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(term), recent search")
        .accessibilityHint("Double tap to search")
    }

    private var suggestedChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.xs) {
                ForEach(model.suggestedCategories, id: \.self) { category in
                    Button {
                        model.applyQueryNow(category)
                        model.commitSearch(category)
                    } label: {
                        Text(category)
                            .cfTextStyle(.footnote)
                            .padding(.horizontal, Space.sm)
                            .padding(.vertical, Space.xs)
                            .background(Capsule().fill(Color.cfSurfaceSecondary))
                            .foregroundStyle(Color.cfContentPrimary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Browse \(category)")
                }
            }
        }
    }

    // MARK: - Search results

    @ViewBuilder
    private var searchResultSections: some View {
        if model.isSearchInFlight && !model.hasResults {
            skeletonRows
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
        } else if model.isShowingNoResults {
            noResultsState
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
        }

        if !model.bookResults.isEmpty {
            Section {
                ForEach(model.bookResults) { result in
                    bookResultRow(result)
                }
            } header: {
                sectionHeader("Books") { EmptyView() }
            }
        }

        if !model.chapterResults.isEmpty {
            Section {
                ForEach(model.chapterResults) { result in
                    chapterResultRow(result)
                }
            } header: {
                sectionHeader("Chapters") { EmptyView() }
            }
        }
    }

    private func bookResultRow(_ result: SearchModel.BookResult) -> some View {
        Button {
            model.commitSearch(model.rawQuery)
            onOpenBook(result.book.bookId)
        } label: {
            resultRowLabel(
                book: result.book,
                title: result.book.title,
                subtitle: result.book.author
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(result.book.title) by \(result.book.author)")
        .accessibilityHint("Double tap to open book")
    }

    private func chapterResultRow(_ result: SearchModel.ChapterResult) -> some View {
        Button {
            model.commitSearch(model.rawQuery)
            if let onOpenChapter {
                onOpenChapter(result.book.bookId, result.chapter.number)
            } else {
                onOpenBook(result.book.bookId)
            }
        } label: {
            resultRowLabel(
                book: result.book,
                title: result.chapter.title,
                subtitle: "\(result.book.title) · Ch. \(result.chapter.number)"
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(result.chapter.title), chapter \(result.chapter.number) of \(result.book.title)"
        )
        .accessibilityHint("Double tap to open chapter")
    }

    private func resultRowLabel(
        book: SearchIndexBook,
        title: String,
        subtitle: String
    ) -> some View {
        HStack(spacing: Space.sm) {
            miniCover(book)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title)
                    .cfTextStyle(.subhead)
                    .foregroundStyle(Color.cfContentPrimary)
                    .lineLimit(2)
                Text(subtitle)
                    .cfTextStyle(.footnote)
                    .foregroundStyle(Color.cfContentSecondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .cfTextStyle(.caption)
                .foregroundStyle(Color.cfContentTertiary)
        }
        .padding(.vertical, Space.xxs)
        .frame(minHeight: .cfIconLarge)
    }

    // MARK: - Mini book cover

    /// A book without emoji artwork still has to read as a book: the glyph
    /// colour is derived from the tile fill (``CoverTilePalette``) rather than
    /// pinned to a role, so it survives Light, Dark, and any brand cover colour
    /// instead of going background-on-background.
    private func miniCover(_ book: SearchIndexBook) -> some View {
        let hex = book.cover?.color
        return ZStack {
            RoundedRectangle(cornerRadius: CFCornerRadius.cover, style: .continuous)
                .fill(CoverTilePalette.fill(forCoverHex: hex))
            if let emoji = book.cover?.emoji {
                Text(emoji)
                    .cfTextStyle(.title)
            } else {
                Image(systemName: "book.closed.fill")
                    .foregroundStyle(CoverTilePalette.glyphTreatment(forCoverHex: hex).glyphColor)
            }
        }
        .frame(width: .cfIconLarge, height: .cfIconLarge)
        .accessibilityHidden(true)
    }

    // MARK: - Loading / empty / error

    /// DS-00 skeleton mirroring the final result-row layout, so results fill in
    /// rather than re-lay-out (spec §State treatments: never a bare spinner).
    private var loadingSkeleton: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            skeletonRows
        }
        .padding(.horizontal, Space.md)
        .padding(.top, Space.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading search index…")
    }

    private var skeletonRows: some View {
        ForEach(0..<5, id: \.self) { _ in
            HStack(spacing: Space.sm) {
                CFSkeleton(RoundedRectangle(cornerRadius: CFCornerRadius.cover, style: .continuous))
                    .frame(width: .cfIconLarge, height: .cfIconLarge)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    CFSkeleton().frame(maxWidth: 180, minHeight: Space.md)
                    CFSkeleton().frame(maxWidth: 110, minHeight: Space.sm)
                }
                Spacer(minLength: 0)
            }
            .accessibilityHidden(true)
        }
    }

    private var noResultsState: some View {
        CFEmptyState(
            systemImage: "magnifyingglass",
            title: "No results for “\(model.committedQuery)”",
            description: "Try a different title, author, or topic.",
            actionLabel: "Clear Search",
            action: { model.applyQueryNow("") }
        )
        .frame(maxWidth: .infinity)
        .padding(.top, Space.xl)
    }

    private var errorState: some View {
        CFErrorState(
            title: model.searchIssue?.title ?? "Search Unavailable",
            message: model.searchIssue?.message
                ?? "ChapterFlow couldn't load search right now. Try again in a moment.",
            systemImage: "magnifyingglass",
            retryLabel: model.isRetrying ? "Retrying…" : "Try Again",
            retry: { Task { await model.retry() } }
        )
        .disabled(model.isRetrying)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Search suggestions (shown below search bar)

    @ViewBuilder
    private var suggestionsList: some View {
        ForEach(model.recentSearches.prefix(5), id: \.self) { term in
            Label(term, systemImage: "clock")
                .searchCompletion(term)
        }
        if model.recentSearches.isEmpty {
            ForEach(model.suggestedCategories.prefix(5), id: \.self) { cat in
                Label(cat, systemImage: "magnifyingglass")
                    .searchCompletion(cat)
            }
        }
    }

    // MARK: - Helpers

    private func sectionHeader<T: View>(
        _ title: String,
        @ViewBuilder trailing: () -> T
    ) -> some View {
        HStack {
            Text(title)
                .cfTextStyle(.footnote)
                .foregroundStyle(Color.cfContentSecondary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing()
        }
    }
}
