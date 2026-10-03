import SwiftUI
import Persistence
import DesignSystem

/// A sheet listing all annotations for the chapter, grouped by type.
///
/// Tapping a highlight scrolls the reader to its anchored block via `onJumpToBlock`.
///
/// "No highlights yet" is shown only once the chapter's annotations were READ
/// and there are none. A failed read says so and offers a retry; before the
/// first read the list says it is loading (CL-014: unknown is not empty). A
/// delete from this list that fails is shown here, and the row stays.
struct AnnotationsListView: View {
    @Bindable var model: AnnotationModel
    /// Called when the user taps an annotation that has a block anchor.
    let onJumpToBlock: (Int) -> Void

    var body: some View {
        NavigationStack {
            Group {
                switch model.loadState {
                case .failed:
                    loadFailedState
                case .notLoaded where model.annotations.isEmpty:
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .loaded where model.annotations.isEmpty:
                    emptyState
                default:
                    annotationList
                }
            }
            .navigationTitle("My Highlights")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.isShowingAnnotationsList = false
                    }
                }
            }
        }
    }

    // MARK: - Content

    private var annotationList: some View {
        List {
            if let failure = model.failure, failure.host == .list {
                Section {
                    listFailureRow(failure)
                }
            }

            let highlights = model.annotations.filter { $0.type == "highlight" }
            let notes = model.annotations.filter { $0.type == "note" }
            let bookmarks = model.annotations.filter { $0.type == "bookmark" }

            if !highlights.isEmpty {
                Section("Highlights") {
                    ForEach(highlights, id: \.annotationId) { ann in
                        HighlightRow(annotation: ann, onJump: {
                            if let blockIndex = anchorBlockIndex(for: ann) {
                                model.isShowingAnnotationsList = false
                                onJumpToBlock(blockIndex)
                            }
                        }, onDelete: {
                            model.deleteAnnotation(ann)
                        })
                    }
                }
            }

            if !notes.isEmpty {
                Section("Notes") {
                    ForEach(notes, id: \.annotationId) { ann in
                        NoteRow(annotation: ann, onJump: {
                            if let blockIndex = anchorBlockIndex(for: ann) {
                                model.isShowingAnnotationsList = false
                                onJumpToBlock(blockIndex)
                            }
                        }, onDelete: {
                            model.deleteAnnotation(ann)
                        })
                    }
                }
            }

            if !bookmarks.isEmpty {
                Section("Bookmark") {
                    ForEach(bookmarks, id: \.annotationId) { ann in
                        HStack {
                            Image(systemName: "bookmark.fill")
                                .foregroundStyle(Color.cfAccent)
                            Text("Chapter bookmarked")
                                .font(.cfBody)
                                .foregroundStyle(Color.cfLabel)
                            Spacer()
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                model.deleteAnnotation(ann)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
#if os(iOS)
        .listStyle(.insetGrouped)
#else
        .listStyle(.inset)
#endif
    }

    private func listFailureRow(_ failure: AnnotationFailure) -> some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.cfStateDanger)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(failure.title)
                    .font(.cf(.headline))
                    .foregroundStyle(Color.cfContentPrimary)
                Text(failure.message)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfContentSecondary)
            }
            Spacer()
            Button("Dismiss") {
                model.dismissFailure()
            }
            .font(.cf(.caption))
        }
        .accessibilityElement(children: .combine)
    }

    private var loadFailedState: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.cf(.title))
                .foregroundStyle(Color.cfStateDanger)
                .accessibilityHidden(true)
            Text("Couldn't load your highlights")
                .font(.cf(.titleS))
                .foregroundStyle(Color.cfContentPrimary)
            Text("Your highlights and notes for this chapter couldn't be read on this device.")
                .font(.cf(.body))
                .foregroundStyle(Color.cfContentSecondary)
                .multilineTextAlignment(.center)
            Button("Try Again") {
                Task { await model.load() }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "highlighter")
                .font(.system(size: 44))
                .foregroundStyle(Color.cfTertiaryLabel)
            Text("No highlights yet")
                .font(.cfTitle3)
                .foregroundStyle(Color.cfLabel)
            Text("Long-press any paragraph to highlight it.")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Private helpers

    private func anchorBlockIndex(for annotation: LocalAnnotation) -> Int? {
        annotation.anchorJSON.flatMap { AnnotationAnchor.from(json: $0) }?.blockIndex
    }
}

// MARK: - Failure copy

extension AnnotationFailure {
    /// What failed, in the reader's words. Nothing here says it reached the account.
    var title: LocalizedStringKey {
        switch action {
        case .highlight: "Highlight not saved"
        case .recolour: "Colour not changed"
        case .note: "Note not saved"
        case .bookmark: "Bookmark not changed"
        case .delete: "Couldn't remove it"
        }
    }

    var message: LocalizedStringKey {
        switch action {
        case .highlight: "The highlight couldn't be saved on this device. Try again."
        case .recolour: "The highlight keeps its colour. Try again."
        case .note: "Your note wasn't saved. Your text is still here, so you can try again."
        case .bookmark: "The bookmark couldn't be changed on this device. Try again."
        case .delete: "It's still here. Try again."
        }
    }
}

// MARK: - Row views

private struct HighlightRow: View {
    let annotation: LocalAnnotation
    let onJump: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onJump) {
            HStack(alignment: .top, spacing: .cfSpacing12) {
                RoundedRectangle(cornerRadius: .cfRadius4)
                    .fill(highlightColor)
                    .frame(width: 4)
                    .frame(maxHeight: .infinity)

                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(annotation.snippet ?? "")
                        .font(.cfBody)
                        .foregroundStyle(Color.cfLabel)
                        .lineLimit(3)

                    if let anchorJSON = annotation.anchorJSON,
                       let anchor = AnnotationAnchor.from(json: anchorJSON) {
                        Text("\(anchor.variantKey.capitalized) · \(anchor.toneKey.capitalized)")
                            .font(.cfCaption2)
                            .foregroundStyle(Color.cfSecondaryLabel)
                    }
                }
                Spacer()
            }
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
            }
        }
        .accessibilityLabel("Highlight: \(annotation.snippet ?? "")")
    }

    private var highlightColor: Color {
        HighlightColor(rawValue: annotation.colorRaw ?? "yellow")?.solidColor ?? .yellow
    }
}

private struct NoteRow: View {
    let annotation: LocalAnnotation
    let onJump: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onJump) {
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                if let snippet = annotation.snippet {
                    Text(snippet)
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .lineLimit(2)
                }
                Text(annotation.content ?? "")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                    .lineLimit(4)
            }
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
            }
        }
        .accessibilityLabel("Note: \(annotation.content ?? "")")
    }
}

#if DEBUG
#Preview("AnnotationsListView — empty") {
    AnnotationsListView(
        model: AnnotationModel(
            bookId: "b1",
            chapterId: "c1",
            variantKey: "medium",
            toneKey: "gentle",
            repository: FakeAnnotationRepository()
        ),
        onJumpToBlock: { _ in }
    )
}
#endif
