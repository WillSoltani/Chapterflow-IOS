import SwiftUI
import DesignSystem
import Models
import CoreKit

// MARK: - NotebookView

/// The reader's notebook: every note, highlight and bookmark the account owns,
/// searchable and filterable by type and tag. Tapping an entry opens a detail
/// sheet for editing.
///
/// Presentation: this is a **pushed destination**, not a tab root. It carries no
/// `NavigationStack` of its own so it inherits the Library tab's stack (the
/// `LibraryRoute.notebook` destination) and gets a real back affordance.
///
/// The screen deliberately shows only the notebook. Saved books have exactly one
/// owner in the app — `LibraryFeature`'s `SavedBooksStore`, rendered as the saved
/// lane on the Library tab — and adding a second shelf here, backed by
/// `NotebookRepository`'s own `/book/me/saved` read, would put two owners on one
/// server fact and let them disagree on screen.
public struct NotebookView: View {

    private let notebookModel: NotebookModel
    private let onNavigateToChapter: (((bookId: String, chapterNumber: Int)) -> Void)?

    @State private var selectedEntry: NotebookEntry?

    public init(
        model: NotebookModel,
        onNavigateToChapter: (((bookId: String, chapterNumber: Int)) -> Void)? = nil
    ) {
        self.notebookModel = model
        self.onNavigateToChapter = onNavigateToChapter
    }

    private var searchTextBinding: Binding<String> {
        Binding(
            get: { notebookModel.searchText },
            set: { notebookModel.searchText = $0 }
        )
    }

    public var body: some View {
        notebookContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.cfGroupedBackground.ignoresSafeArea())
            .navigationTitle("Notebook")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
            #if os(iOS)
            .searchable(
                text: searchTextBinding,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search notes, highlights, tags…"
            )
            #else
            .searchable(text: searchTextBinding, prompt: "Search notes, highlights, tags…")
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if notebookModel.hasActiveFilters {
                        Button("Clear") { notebookModel.clearFilters() }
                            .foregroundStyle(Color.cfAccent)
                    }
                }
            }
            .sheet(item: $selectedEntry) { entry in
                NotebookEntryDetailSheet(
                    entry: entry,
                    isUnsynced: notebookModel.isUnsynced(entry.entryId),
                    onSave: { content, tags in
                        Task { await notebookModel.saveEdit(
                            entryId: entry.entryId, content: content, tags: tags
                        ) }
                    },
                    onDelete: {
                        Task { await notebookModel.deleteEntry(entryId: entry.entryId) }
                    },
                    onNavigateToChapter: onNavigateToChapter
                )
            }
            .task { notebookModel.load() }
    }

    // MARK: - Notebook content

    private var notebookContent: some View {
        VStack(spacing: 0) {
            // Write-truth first: what the app has failed to save is said before
            // anything it did save, and it is said on every notebook state.
            if let notice = notebookModel.mutationNotice {
                NotebookMutationNoticeBanner(
                    notice: notice,
                    canRetry: notebookModel.retryableBlockedCount > 0,
                    onRetry: { Task { await notebookModel.retryBlockedMutations() } },
                    onDismiss: { notebookModel.dismissMutationNotice() }
                )
                .padding(.top, .cfSpacing8)
            }
            // Unknown (nil) is said too: it is not "nothing unsaved".
            if notebookModel.blockedMutationCount != 0 {
                NotebookBlockedWritesBanner(
                    blockedCount: notebookModel.blockedMutationCount,
                    retryableCount: notebookModel.retryableBlockedCount,
                    onRetry: { Task { await notebookModel.retryBlockedMutations() } }
                )
            }

            // A refresh that failed over notes that are already here degrades to
            // a banner: the notes below it are kept, exactly as the Library tab
            // keeps its cached catalog when the saved lane fails (AGENTS §15).
            if let error = notebookModel.refreshFailure {
                NotebookRefreshFailureBanner(error: error) {
                    Task { await notebookModel.refresh() }
                }
            }

            if !notebookModel.allEntries.isEmpty {
                notebookList
            } else if let error = notebookModel.blockingLoadError {
                // Nothing cached to keep, so the failure is the whole screen.
                NotebookLoadFailureState(error: error) {
                    Task { await notebookModel.refresh() }
                }
            } else if notebookModel.isInitialLoading {
                NotebookLoadingState()
            } else {
                NotebookEmptyState()
            }
        }
    }

    // MARK: - Notebook list

    private var notebookList: some View {
        ScrollView {
            VStack(spacing: 0) {
                // Type filter pills
                typeFilterRow

                // Tag filter chips (only when tags exist)
                if !notebookModel.availableTags.isEmpty {
                    tagFilterRow
                        .padding(.bottom, .cfSpacing8)
                }

                // Result count when filtered
                if notebookModel.hasActiveFilters {
                    HStack {
                        Text("\(notebookModel.filteredEntries.count) result\(notebookModel.filteredEntries.count == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(Color.cfSecondaryLabel)
                        Spacer()
                    }
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.bottom, .cfSpacing8)
                }

                if notebookModel.filteredEntries.isEmpty {
                    NotebookNoResultsState { notebookModel.clearFilters() }
                } else {
                    LazyVStack(spacing: 0, pinnedViews: []) {
                        ForEach(notebookModel.filteredEntries) { entry in
                            NotebookEntryRowView(
                                entry: entry,
                                isUnsynced: notebookModel.isUnsynced(entry.entryId)
                            )
                                .padding(.horizontal, .cfSpacing16)
                                .padding(.vertical, .cfSpacing4)
                                .contentShape(Rectangle())
                                .onTapGesture { selectedEntry = entry }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    // Only where the delete can land.
                                    if NotebookEntryCapability(entry: entry).canDelete {
                                        Button(role: .destructive) {
                                            Task { await notebookModel.deleteEntry(entryId: entry.entryId) }
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                }
                            Divider()
                                .padding(.leading, 56)
                        }
                    }
                    .background(Color.cfBackground)
                    .clipShape(RoundedRectangle(cornerRadius: .cfRadius12))
                    .padding(.horizontal, .cfSpacing16)
                }
            }
            .padding(.bottom, .cfSpacing40)
        }
        .refreshable { await notebookModel.refresh() }
    }

    // MARK: - Type filter row

    private var typeFilterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: .cfSpacing8) {
                TypeFilterChip(
                    label: "All",
                    systemImage: "square.grid.2x2",
                    isSelected: notebookModel.selectedTypeFilter == nil
                ) {
                    notebookModel.selectedTypeFilter = nil
                }
                // The list never requests captures (no `include=captures`), so a
                // Capture chip would filter to a list that is always empty.
                ForEach(NotebookEntryType.allCases.filter { $0 != .capture }, id: \.rawValue) { type in
                    TypeFilterChip(
                        label: type.displayName,
                        systemImage: type.systemImage,
                        isSelected: notebookModel.selectedTypeFilter == type
                    ) {
                        notebookModel.selectedTypeFilter = (notebookModel.selectedTypeFilter == type)
                            ? nil : type
                    }
                }
            }
            .padding(.horizontal, .cfSpacing16)
            .padding(.vertical, .cfSpacing8)
        }
    }

    // MARK: - Tag filter row

    private var tagFilterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: .cfSpacing8) {
                ForEach(notebookModel.availableTags, id: \.self) { tag in
                    TagChip(
                        tag: tag,
                        isSelected: notebookModel.selectedTags.contains(tag)
                    )
                    .onTapGesture { notebookModel.toggleTag(tag) }
                }
            }
            .padding(.horizontal, .cfSpacing16)
        }
    }

}

// MARK: - TypeFilterChip

private struct TypeFilterChip: View {
    let label: String
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(label, systemImage: systemImage)
                .font(.subheadline)
                .fontWeight(isSelected ? .semibold : .regular)
                .foregroundStyle(isSelected ? Color.cfBackground : Color.cfLabel)
                .padding(.horizontal, .cfSpacing12)
                .padding(.vertical, .cfSpacing8)
                .background(
                    isSelected ? Color.cfAccent : Color.cfSecondaryBackground,
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Previews
//
// Previews wrap the screen in a `NavigationStack` because the real one is
// supplied by the Library tab it is pushed onto.

private func notebookPreview(_ model: NotebookModel) -> some View {
    NavigationStack {
        NotebookView(model: model, onNavigateToChapter: { _ in })
    }
}

#if DEBUG
#Preview("Notebook — Light") {
    notebookPreview(.preview)
}

#Preview("Notebook — Dark") {
    notebookPreview(.preview)
        .preferredColorScheme(.dark)
}

#Preview("Notebook — XXL Text") {
    notebookPreview(.preview)
        .dynamicTypeSize(.accessibility3)
}

#Preview("Notebook — Unsaved Writes") {
    notebookPreview(.previewUnsynced)
}

#Preview("Notebook — Empty") {
    notebookPreview(.previewEmpty)
}

#Preview("Notebook — Loading") {
    notebookPreview(.previewLoading)
}

#Preview("Notebook — Offline") {
    notebookPreview(.previewOffline)
}

#Preview("Notebook — Error") {
    notebookPreview(.previewFailed)
}

#Preview("Notebook — Refresh Failed Over Notes") {
    notebookPreview(.previewRefreshFailed)
}

#Preview("Notebook — Offline Over Notes") {
    notebookPreview(.previewRefreshOffline)
}
#endif
