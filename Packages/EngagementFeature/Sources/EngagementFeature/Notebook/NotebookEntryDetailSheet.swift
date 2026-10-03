import SwiftUI
import DesignSystem
import Models
import Networking

// MARK: - NotebookEntryCapability

/// What an entry's server representation lets the app offer (W1 contract,
/// `notebook/route.ts` at BACKEND e37a8b2). A pure decision, so every control
/// that edits or deletes an entry asks the same question.
///
/// - Edit: only a first-class note (`note:<uuid>`) the server marks `mutable`.
///   PATCH applies `content`/`tags` to nothing else (`unsupported_update`,
///   `entry_read_only`).
/// - Delete: an entry the server marks `mutable`, or — where `mutable` is
///   unknown, as on the deployed `ef6f6a7ee` route — a `highlight:<uuid>`, the
///   one id that route deletes.
/// - Neither for a derived entry (`note:<book>:<n>`, `bookmark:<book>:<n>:<i>`,
///   `commitment:*`) or one marked `mutable: false`.
/// - Chapter navigation only for an entry made in a chapter: a book-level note
///   (`chapterNumber: null`) has no chapter to open.
public struct NotebookEntryCapability: Sendable, Equatable {
    public let canEdit: Bool
    public let canDelete: Bool
    public let showsChapterNavigation: Bool

    public init(entry: NotebookEntry) {
        let id = entry.entryId
        let derived = Self.isDerivedId(id)
        canEdit = !derived && entry.mutable == true && NotebookEntryID.isFirstClassNote(id)
        canDelete = !derived && (entry.mutable == true || (entry.mutable == nil && Self.isHighlightUUID(id)))
        showsChapterNavigation = entry.chapterNumber != nil
    }

    /// A highlight or a first-class `note:`/`bookmark:`/`capture:` id: the ids
    /// `DELETE ?id=` can address.
    static func isDeletableId(_ id: String) -> Bool {
        if isHighlightUUID(id) { return true }
        guard let colon = id.firstIndex(of: ":"),
              ["note", "bookmark", "capture"].contains(String(id[..<colon])) else { return false }
        let rest = id[id.index(after: colon)...]
        return !rest.isEmpty && !rest.contains(":")
    }

    private static func isHighlightUUID(_ id: String) -> Bool {
        let rest = id.dropFirst(NotebookEntryID.highlightPrefix.count)
        return NotebookEntryID.isHighlight(id) && !rest.isEmpty && !rest.contains(":")
    }

    /// Projections of other records: `commitment:*`, or a note/bookmark id with
    /// more than one segment after its namespace.
    private static func isDerivedId(_ id: String) -> Bool {
        if id.hasPrefix("commitment:") { return true }
        guard id.hasPrefix("note:") || id.hasPrefix("bookmark:"),
              let colon = id.firstIndex(of: ":") else { return false }
        return id[id.index(after: colon)...].contains(":")
    }
}

// MARK: - NotebookEntryDetailSheet

/// Full-screen sheet for viewing, editing, and deleting a notebook entry.
///
/// Editable fields: `content` (text body) and `tags` (comma-separated chip input).
/// Non-editable: `quote`, book/chapter context, type.
struct NotebookEntryDetailSheet: View {

    let entry: NotebookEntry
    /// The server has not accepted this entry's latest edit. The editor opens on
    /// the reader's own text and says plainly that it is not saved.
    let isUnsynced: Bool
    let onSave: (String, [String]) -> Void
    let onDelete: () -> Void
    /// Opens the chapter the entry was made in, or `nil` when the host has no
    /// reader to open — in which case the control is not drawn at all rather
    /// than drawn inert (AGENTS §3).
    let onNavigateToChapter: (((bookId: String, chapterNumber: Int)) -> Void)?

    @State private var editContent: String
    @State private var tagInput: String
    @State private var isEditing = false
    @State private var showDeleteConfirm = false
    @Environment(\.dismiss) private var dismiss

    private var capability: NotebookEntryCapability { NotebookEntryCapability(entry: entry) }

    init(
        entry: NotebookEntry,
        isUnsynced: Bool = false,
        onSave: @escaping (String, [String]) -> Void,
        onDelete: @escaping () -> Void,
        onNavigateToChapter: (((bookId: String, chapterNumber: Int)) -> Void)? = nil
    ) {
        self.entry = entry
        self.isUnsynced = isUnsynced
        self.onSave = onSave
        self.onDelete = onDelete
        self.onNavigateToChapter = onNavigateToChapter
        _editContent = State(initialValue: entry.content ?? "")
        _tagInput = State(initialValue: entry.effectiveTags.joined(separator: ", "))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: .cfSpacing20) {
                    if isUnsynced {
                        unsavedNotice
                    }

                    // Context header
                    contextSection

                    // Quote (read-only)
                    if let quote = entry.quote, !quote.isEmpty {
                        quoteSection(quote)
                    }

                    // Content
                    contentSection

                    // Tags
                    tagsSection

                    // Navigate to chapter button — only when there is both a
                    // chapter to open and a host that can open it.
                    if capability.showsChapterNavigation,
                       let chapterNum = entry.chapterNumber, let navigate = onNavigateToChapter {
                        navigateButton(chapterNum: chapterNum, navigate: navigate)
                    }

                    Spacer(minLength: .cfSpacing40)
                }
                .padding(.cfSpacing16)
            }
            .background(Color.cfGroupedBackground.ignoresSafeArea())
            .navigationTitle(entry.type.displayName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                // Only actions the entry's server representation can land
                // (``NotebookEntryCapability``); with neither, no menu at all.
                if capability.canEdit || capability.canDelete {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            if capability.canEdit {
                                Button(isEditing ? "Stop Editing" : "Edit") {
                                    if isEditing { saveChanges() }
                                    isEditing.toggle()
                                }
                            }
                            if capability.canDelete {
                                Button(role: .destructive) {
                                    showDeleteConfirm = true
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
                if isEditing {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { saveChanges() }
                            .fontWeight(.semibold)
                    }
                }
            }
            .confirmationDialog(
                "Delete Entry",
                isPresented: $showDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    onDelete()
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This entry will be removed from your notebook.")
            }
        }
    }

    // MARK: - Sub-views

    /// The unsaved-edit treatment. The text below it is the reader's own, taken
    /// from the durable outbox — not the server's older copy — and this says so
    /// rather than letting the editor imply the change landed.
    private var unsavedNotice: some View {
        CFInlineStateView(
            state: CFInlineState(
                kind: .error,
                title: "Not Saved to Your Account",
                message: "This is the text you wrote. It's kept on this device, and ChapterFlow hasn't been able to save it to your account."
            )
        )
    }

    private var contextSection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            HStack(spacing: .cfSpacing8) {
                Image(systemName: entry.type.systemImage)
                    .font(.subheadline)
                    .foregroundStyle(Color.cfAccent)
                Text(entry.type.displayName)
                    .font(.subheadline)
                    .foregroundStyle(Color.cfAccent)
            }
            if let bookTitle = entry.bookTitle {
                Text(bookTitle)
                    .font(.headline)
                    .foregroundStyle(Color.cfLabel)
            }
            if let chapterTitle = entry.chapterTitle,
               let chapterNum = entry.chapterNumber {
                Text("Chapter \(chapterNum): \(chapterTitle)")
                    .font(.subheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
            } else if let chapterNum = entry.chapterNumber {
                Text("Chapter \(chapterNum)")
                    .font(.subheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
    }

    private func quoteSection(_ quote: String) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Label("Excerpt", systemImage: "text.quote")
                .font(.caption)
                .foregroundStyle(Color.cfSecondaryLabel)
                .textCase(.uppercase)
                .tracking(0.6)

            Text(quote)
                .font(.body)
                .italic()
                .foregroundStyle(Color.cfSecondaryLabel)
                .padding(.cfSpacing12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius8))
        }
    }

    private var contentSection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Label("Note", systemImage: "pencil")
                .font(.caption)
                .foregroundStyle(Color.cfSecondaryLabel)
                .textCase(.uppercase)
                .tracking(0.6)

            if isEditing {
                TextEditor(text: $editContent)
                    .font(.body)
                    .foregroundStyle(Color.cfLabel)
                    .frame(minHeight: 120)
                    .padding(.cfSpacing8)
                    .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius8))
                    .overlay(
                        RoundedRectangle(cornerRadius: .cfRadius8)
                            .stroke(Color.cfAccent, lineWidth: 1)
                    )
            } else {
                Text(editContent.isEmpty ? "No content" : editContent)
                    .font(.body)
                    .foregroundStyle(editContent.isEmpty ? Color.cfTertiaryLabel : Color.cfLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.cfSpacing12)
                    .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius8))
            }
        }
    }

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Label("Tags", systemImage: "tag")
                .font(.caption)
                .foregroundStyle(Color.cfSecondaryLabel)
                .textCase(.uppercase)
                .tracking(0.6)

            if isEditing {
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    TextField("Add tags, separated by commas", text: $tagInput)
                        .font(.body)
                        .padding(.cfSpacing12)
                        .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius8))
                        .overlay(
                            RoundedRectangle(cornerRadius: .cfRadius8)
                                .stroke(Color.cfAccent, lineWidth: 1)
                        )
                    Text("Separate tags with commas")
                        .font(.caption)
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
            } else {
                let tags = parsedTags(from: tagInput)
                if tags.isEmpty {
                    Text("No tags")
                        .font(.body)
                        .foregroundStyle(Color.cfTertiaryLabel)
                } else {
                    FlowLayout(spacing: .cfSpacing8) {
                        ForEach(tags, id: \.self) { tag in
                            TagChip(tag: tag, isSelected: false)
                        }
                    }
                }
            }
        }
    }

    private func navigateButton(
        chapterNum: Int,
        navigate: @escaping ((bookId: String, chapterNumber: Int)) -> Void
    ) -> some View {
        Button {
            guard !entry.bookId.isEmpty else { return }
            navigate((bookId: entry.bookId, chapterNumber: chapterNum))
            dismiss()
        } label: {
            Label("Open Source Chapter", systemImage: "arrow.right.circle")
                .font(.callout)
                .foregroundStyle(Color.cfAccent)
                .frame(maxWidth: .infinity)
                .padding(.cfSpacing12)
                .background(Color.cfAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: .cfRadius12))
        }
        .accessibilityHint("Opens the chapter where this entry was made")
    }

    // MARK: - Helpers

    private func saveChanges() {
        let tags = parsedTags(from: tagInput)
        onSave(editContent, tags)
        isEditing = false
    }

    private func parsedTags(from input: String) -> [String] {
        input
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

// MARK: - FlowLayout

/// A simple wrapping HStack for tag chips.
private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var width: CGFloat = 0
        var height: CGFloat = 0
        var rowHeight: CGFloat = 0
        var rowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth + size.width + (rowWidth > 0 ? spacing : 0) > maxWidth {
                width = max(width, rowWidth)
                height += rowHeight + spacing
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth += size.width + (rowWidth > 0 ? spacing : 0)
                rowHeight = max(rowHeight, size.height)
            }
        }
        return CGSize(width: max(width, rowWidth), height: height + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX && x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Preview

#Preview("Detail Sheet — Note") {
    NotebookEntryDetailSheet(
        entry: NotebookEntry.previewEntries[0],
        onSave: { _, _ in },
        onDelete: {},
        onNavigateToChapter: { _ in }
    )
}

#Preview("Detail Sheet — Unsaved Edit") {
    NotebookEntryDetailSheet(
        entry: NotebookEntry.previewEntries[0].replacingContent("what I actually wrote"),
        isUnsynced: true,
        onSave: { _, _ in },
        onDelete: {},
        onNavigateToChapter: { _ in }
    )
}

#Preview("Detail Sheet — Highlight") {
    NotebookEntryDetailSheet(
        entry: NotebookEntry.previewEntries[2],
        onSave: { _, _ in },
        onDelete: {},
        onNavigateToChapter: { _ in }
    )
    .preferredColorScheme(.dark)
}
