import SwiftUI
import DesignSystem

/// A modal sheet for composing and saving an annotation note.
///
/// Presented by `ReaderControlSurface` when `AnnotationModel.isShowingNoteEditor` is `true`.
///
/// The draft lives on the model (``AnnotationModel/noteDraft``), so it outlives
/// a failed save. Save closes the sheet only after the note commits (CL-014);
/// a failure keeps the text and says it was not saved. Cancel on a draft with
/// text asks before discarding it, and a swipe-down cannot close the sheet
/// while it holds text or is saving it (CL-158).
struct NoteEditorView: View {
    @Bindable var model: AnnotationModel
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: .cfSpacing16) {
                TextEditor(text: $model.noteDraft)
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                    .focused($focused)
                    .padding(.cfSpacing4)
                    .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius8))
                    .frame(minHeight: 140)

                if let failure = model.failure, failure.host == .noteEditor {
                    Label {
                        Text(failure.message)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .accessibilityHidden(true)
                    }
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfStateDanger)
                }

                Spacer()
            }
            .padding(.cfSpacing20)
            .navigationTitle("Add Note")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.cancelNoteEditing()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await model.commitNote() }
                    }
                    .disabled(!NoteDraftGuard.isDirty(model.noteDraft) || model.isSavingNote)
                    .fontWeight(.semibold)
                }
            }
            .confirmationDialog(
                "Discard this note?",
                isPresented: $model.isConfirmingNoteDiscard,
                titleVisibility: .visible
            ) {
                Button("Discard Note", role: .destructive) {
                    model.discardNoteDraft()
                }
                Button("Keep Editing", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(model.noteEditorBlocksInteractiveDismiss)
        .onAppear { focused = true }
    }
}

// MARK: - Draft guard

/// When the note editor may close, kept out of the view so it is testable
/// (CL-158). A draft is "dirty" when it holds any non-whitespace text.
enum NoteDraftGuard {
    enum CancelOutcome: Equatable {
        /// Nothing to lose: close at once.
        case close
        /// Text would be lost: ask first, and keep the editor open.
        case confirmDiscard
    }

    static func isDirty(_ draft: String) -> Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func cancelOutcome(draft: String) -> CancelOutcome {
        isDirty(draft) ? .confirmDiscard : .close
    }

    static func blocksInteractiveDismiss(draft: String, isSaving: Bool) -> Bool {
        isSaving || isDirty(draft)
    }
}

#if DEBUG
#Preview("NoteEditorView") {
    NoteEditorView(model: AnnotationModel(
        bookId: "book-1",
        chapterId: "ch-1",
        variantKey: "medium",
        toneKey: "gentle",
        repository: FakeAnnotationRepository()
    ))
}
#endif
