import Foundation
import Persistence
import Testing
@testable import ReaderFeature

/// W3-NOTEBOOK red-team G, H and I (CL-014, Invariants 8-10).
///
/// `AnnotationModel` swallowed every failure: a load that threw rendered "No
/// highlights yet", a note was dismissed before its save resolved (and lost if
/// it failed), a delete removed the row before the commit, and highlight and
/// bookmark taps that failed did nothing. Each failure is now a state the
/// reader sees, published for the surface that started it, and nothing is shown
/// as done before the repository's local commit returns.
@Suite("Annotation failure surface", .serialized)
@MainActor
struct AnnotationFailureSurfaceTests {

    @Test("a saveNote whose repository throws keeps the typed text, sets the failure, and does not report the editor dismissed")
    func failedNoteSaveKeepsTheDraft() async {
        let repository = FailingAnnotationRepository(failing: [.addNote])
        let model = makeModel(repository)
        model.beginAddingNote(blockIndex: 1, blockText: "The cue", blockType: "paragraph")
        model.noteDraft = "Make the cue obvious."

        let saved = await model.commitNote()

        #expect(saved == false)
        #expect(model.noteDraft == "Make the cue obvious.")
        #expect(model.isShowingNoteEditor == true)
        #expect(model.failure == AnnotationFailure(action: .note, host: .noteEditor))
        #expect(model.annotations.isEmpty)

        // The retry saves the SAME text, with the same anchor, and only then closes.
        repository.failing = []
        #expect(await model.commitNote() == true)
        #expect(model.isShowingNoteEditor == false)
        #expect(model.noteDraft.isEmpty)
        #expect(model.failure == nil)
        #expect(repository.savedNotes.map(\.content) == ["Make the cue obvious."])
        #expect(repository.savedNotes.first?.blockIndex == 1)
    }

    @Test("the legacy saveNote(content:) entry point also keeps the editor open on failure")
    func legacySaveNoteEntryPointKeepsTheEditorOpen() async {
        let repository = FailingAnnotationRepository(failing: [.addNote])
        let model = makeModel(repository)
        model.beginAddingNote(blockIndex: 0, blockText: "Hello", blockType: "paragraph")
        model.saveNote(content: "typed")
        await drainMainActor()
        #expect(model.isShowingNoteEditor == true)
        #expect(model.noteDraft == "typed")
        #expect(model.failure?.action == .note)
    }

    @Test("a throwing load exposes a load failure distinct from the empty state")
    func failedLoadIsNotEmpty() async {
        let failing = makeModel(FailingAnnotationRepository(failing: [.load]))
        #expect(failing.loadState == .notLoaded)
        await failing.load()
        #expect(failing.loadState == .failed)

        let empty = makeModel(FailingAnnotationRepository(failing: []))
        await empty.load()
        #expect(empty.loadState == .loaded)
        #expect(empty.annotations.isEmpty)
        #expect(failing.loadState != empty.loadState)
    }

    @Test("a delete whose repository throws leaves the annotation in annotations and surfaces the failure")
    func failedDeleteLeavesTheRow() async throws {
        let repository = FailingAnnotationRepository(failing: [.delete])
        let row = LocalAnnotation(bookId: "book-1", chapterId: "ch-1", type: "note", content: "keep me")
        repository.store = [row]
        let model = makeModel(repository)
        await model.load()

        model.deleteAnnotation(row)
        #expect(model.annotations.count == 1)   // not removed before the commit
        await drainMainActor()

        #expect(model.annotations.map(\.annotationId) == [row.annotationId])
        #expect(model.failure == AnnotationFailure(action: .delete, host: .list))

        // A delete that commits removes it, and only then.
        repository.failing = []
        let removed = await model.performDelete(row, host: .list)
        #expect(removed)
        #expect(model.annotations.isEmpty)
        #expect(model.failure == nil)
    }

    @Test("a highlight or bookmark tap whose commit fails raises a visible failure on its own surface")
    func failedHighlightAndBookmarkAreVisible() async {
        let repository = FailingAnnotationRepository(failing: [.addHighlight, .toggleBookmark])
        let model = makeModel(repository)
        await model.load()

        model.chooseHighlightColour(.yellow, blockIndex: 4, blockText: "Hello", blockType: "paragraph")
        await model.settleHighlightWork()
        #expect(model.failure == AnnotationFailure(action: .highlight, host: .block(4)))
        #expect(model.annotations.isEmpty)

        model.dismissFailure()
        model.toggleBookmark()
        await drainMainActor()
        #expect(model.failure == AnnotationFailure(action: .bookmark, host: .reader))
        #expect(model.hasBookmark == false)
    }

    @Test("the annotation views show failures and the failed-load state")
    func viewsRenderTheFailureState() throws {
        let list = try Self.source("Views/Annotation/AnnotationsListView.swift")
        #expect(list.contains("case .failed:"))
        #expect(list.contains("loadFailedState"))
        #expect(list.contains("failure.host == .list"))
        #expect(!list.contains("if model.annotations.isEmpty {"))
        let block = try Self.source("Views/Annotation/AnnotatedBlock.swift")
        #expect(block.contains("annotationModel.failure?.host == .block(blockIndex)"))
        let editor = try Self.source("Views/Annotation/NoteEditorView.swift")
        #expect(editor.contains("failure.host == .noteEditor"))
        #expect(editor.contains("Task { await model.commitNote() }"))
        #expect(!editor.contains("model.isShowingNoteEditor = false"))
    }

    // MARK: - Harness

    private static func source(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/ReaderFeature")
            .appendingPathComponent(relative)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func makeModel(_ repository: FailingAnnotationRepository) -> AnnotationModel {
        AnnotationModel(
            bookId: "book-1",
            chapterId: "ch-1",
            variantKey: "medium",
            toneKey: "gentle",
            repository: repository
        )
    }

    /// Lets the model's unstructured tasks run to completion.
    private func drainMainActor() async {
        for _ in 0..<10 { await Task.yield() }
    }
}

/// An annotation store whose chosen operations throw, as a full disk or a
/// closed account scope would.
@MainActor
private final class FailingAnnotationRepository: AnnotationRepository {
    enum Operation: Hashable { case load, addHighlight, addNote, toggleBookmark, delete, recolour }

    struct SavedNote { let content: String; let blockIndex: Int? }

    var failing: Set<Operation>
    var store: [LocalAnnotation] = []
    private(set) var savedNotes: [SavedNote] = []

    init(failing: Set<Operation>) {
        self.failing = failing
    }

    private func check(_ operation: Operation) throws {
        if failing.contains(operation) { throw CocoaError(.fileWriteOutOfSpace) }
    }

    func loadAnnotations(bookId: String, chapterId: String) async throws -> [LocalAnnotation] {
        try check(.load)
        return store
    }

    func addHighlight(
        bookId: String, chapterId: String, anchor: AnnotationAnchor, color: HighlightColor
    ) async throws -> LocalAnnotation {
        try check(.addHighlight)
        let row = LocalAnnotation(
            bookId: bookId, chapterId: chapterId, type: "highlight",
            anchorJSON: anchor.asJSON(), colorRaw: color.rawValue, snippet: anchor.snippet
        )
        store.append(row)
        return row
    }

    func addNote(
        bookId: String, chapterId: String, anchor: AnnotationAnchor?, content: String
    ) async throws -> LocalAnnotation {
        try check(.addNote)
        savedNotes.append(SavedNote(content: content, blockIndex: anchor?.blockIndex))
        let row = LocalAnnotation(
            bookId: bookId, chapterId: chapterId, type: "note", anchorJSON: anchor?.asJSON(), content: content
        )
        store.append(row)
        return row
    }

    func toggleBookmark(bookId: String, chapterId: String) async throws -> LocalAnnotation? {
        try check(.toggleBookmark)
        let row = LocalAnnotation(bookId: bookId, chapterId: chapterId, type: "bookmark")
        store.append(row)
        return row
    }

    func deleteAnnotation(_ annotation: LocalAnnotation) async throws {
        try check(.delete)
        store.removeAll { $0.annotationId == annotation.annotationId }
    }

    func recolourHighlight(_ annotation: LocalAnnotation, to color: HighlightColor) async throws {
        try check(.recolour)
        annotation.colorRaw = color.rawValue
    }
}
