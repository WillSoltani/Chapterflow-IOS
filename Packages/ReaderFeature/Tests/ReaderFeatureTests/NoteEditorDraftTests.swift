import Foundation
import Testing
@testable import ReaderFeature

/// W3-NOTEBOOK red-team V (CL-158, Invariant 8a): a note editor holding
/// non-whitespace text never discards it silently. Cancel asks first and the
/// editor stays open; a swipe-down is refused while the draft is dirty (or
/// saving); an empty editor still closes at once.
///
/// The view cannot be driven from a package test, so the decision lives in
/// ``NoteDraftGuard`` and on ``AnnotationModel``; the last test pins that
/// `NoteEditorView` is wired to exactly that decision.
@Suite("Note editor draft guard")
@MainActor
struct NoteEditorDraftTests {

    @Test("with text, Cancel requests confirmation and leaves isShowingNoteEditor true; interactive dismiss is disabled while dirty; empty Cancel closes")
    func cancelAndSwipeNeverDiscardADirtyDraft() {
        let model = makeModel()
        model.beginAddingNote(blockIndex: 0, blockText: "Hello", blockType: "paragraph")
        model.noteDraft = "half a thought"

        #expect(model.noteEditorBlocksInteractiveDismiss)
        model.cancelNoteEditing()
        #expect(model.isConfirmingNoteDiscard)
        #expect(model.isShowingNoteEditor)
        #expect(model.noteDraft == "half a thought")

        // "Keep Editing" leaves everything; "Discard Note" closes and clears.
        model.isConfirmingNoteDiscard = false
        #expect(model.isShowingNoteEditor)
        model.cancelNoteEditing()
        model.discardNoteDraft()
        #expect(model.isShowingNoteEditor == false)
        #expect(model.noteDraft.isEmpty)
        #expect(model.isConfirmingNoteDiscard == false)

        // An empty (or whitespace-only) editor closes at once and can be swiped away.
        model.beginAddingNote(blockIndex: 0, blockText: "Hello", blockType: "paragraph")
        model.noteDraft = "  \n "
        #expect(model.noteEditorBlocksInteractiveDismiss == false)
        model.cancelNoteEditing()
        #expect(model.isConfirmingNoteDiscard == false)
        #expect(model.isShowingNoteEditor == false)
    }

    @Test("the guard: dirty means any non-whitespace text, and saving also blocks a swipe")
    func guardDecisions() {
        #expect(NoteDraftGuard.isDirty("x"))
        #expect(!NoteDraftGuard.isDirty(" \t\n"))
        #expect(NoteDraftGuard.cancelOutcome(draft: "x") == .confirmDiscard)
        #expect(NoteDraftGuard.cancelOutcome(draft: "") == .close)
        #expect(NoteDraftGuard.blocksInteractiveDismiss(draft: "x", isSaving: false))
        #expect(NoteDraftGuard.blocksInteractiveDismiss(draft: "", isSaving: true))
        #expect(!NoteDraftGuard.blocksInteractiveDismiss(draft: "", isSaving: false))
    }

    @Test("beginAddingNote starts from an empty draft")
    func beginAddingNoteClearsTheDraft() {
        let model = makeModel()
        model.noteDraft = "stale"
        model.beginAddingNote(blockIndex: 0, blockText: "Hello", blockType: "paragraph")
        #expect(model.noteDraft.isEmpty)
    }

    @Test("NoteEditorView asks through the model and disables swipe-dismiss while dirty")
    func viewIsWiredToTheGuard() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/ReaderFeature/Views/Annotation/NoteEditorView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains(".interactiveDismissDisabled(model.noteEditorBlocksInteractiveDismiss)"))
        #expect(source.contains("model.cancelNoteEditing()"))
        #expect(source.contains("isPresented: $model.isConfirmingNoteDiscard"))
        #expect(source.contains("model.discardNoteDraft()"))
        #expect(source.contains("TextEditor(text: $model.noteDraft)"))
    }

    private func makeModel() -> AnnotationModel {
        AnnotationModel(
            bookId: "book-1",
            chapterId: "ch-1",
            variantKey: "medium",
            toneKey: "gentle",
            repository: FakeAnnotationRepository()
        )
    }
}
