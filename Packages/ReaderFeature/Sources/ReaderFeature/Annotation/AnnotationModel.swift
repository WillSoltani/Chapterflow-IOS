import Foundation
import Observation
import Persistence

/// Manages all annotation state for a single chapter view.
///
/// Filters which annotations are painted as highlights vs. shown as cross-variant
/// badges based on the reader's active (variant, tone) pair. `annotations`
/// changes only after the repository's local commit returns: nothing is shown
/// as made, changed or removed before it is (CL-014). A commit that fails is
/// published as ``failure`` for the surface that started it, and a read that
/// fails is ``AnnotationLoadState/failed``, never an empty chapter.
@Observable
@MainActor
public final class AnnotationModel {

    // MARK: - Public state

    /// All annotations for the current chapter (highlights, notes, bookmarks),
    /// oldest change first: a recolour moves its row to the end.
    public private(set) var annotations: [LocalAnnotation] = []

    /// Whether `annotations` has been read. Unknown is not empty: before a
    /// successful read, or after a failed one, the chapter's annotations are
    /// not known to be none.
    public private(set) var loadState: AnnotationLoadState = .notLoaded

    /// The latest annotation action whose commit failed, until it is dismissed
    /// or the same action succeeds. Its ``AnnotationFailure/host`` names where
    /// it is shown; a `.reader` failure (the bookmark toggle) has its host in
    /// the reader chrome, outside this package's annotation views.
    public private(set) var failure: AnnotationFailure?

    /// Whether the note-editor sheet is visible.
    public var isShowingNoteEditor = false

    /// The note being written. It survives a failed save and is cleared only
    /// when the note commits or the reader confirms discarding it.
    public var noteDraft = ""

    /// Whether a note save is committing (the editor cannot be dismissed).
    public private(set) var isSavingNote = false

    /// Whether Cancel is asking the reader to confirm discarding a draft.
    public var isConfirmingNoteDiscard = false

    /// Whether the full annotations list sheet is visible.
    public var isShowingAnnotationsList = false

    // MARK: - Injected callbacks

    /// Called when the user taps "Ask about this" on a block.
    public var onAskAboutSelection: ((String) -> Void)?

    /// Called when the user taps a cross-variant badge to switch depth/tone.
    public var onSwitchVariantTone: ((String, String) -> Void)?

    // MARK: - Internal configuration

    public let bookId: String
    public let chapterId: String

    /// Raw value of the currently active `VariantKey`.
    public private(set) var currentVariantKey: String
    /// Raw value of the currently active `ToneKey`.
    public private(set) var currentToneKey: String

    @ObservationIgnored private let repository: any AnnotationRepository
    @ObservationIgnored private var pendingNoteAnchor: AnnotationAnchor?
    /// Highlight writes run one after another, so a colour chosen while the
    /// previous choice is still committing sees the row that choice made.
    @ObservationIgnored private var highlightWork: Task<Void, Never>?

    // MARK: - Init

    public init(
        bookId: String,
        chapterId: String,
        variantKey: String,
        toneKey: String,
        repository: any AnnotationRepository
    ) {
        self.bookId = bookId
        self.chapterId = chapterId
        self.currentVariantKey = variantKey
        self.currentToneKey = toneKey
        self.repository = repository
    }

    // MARK: - Lifecycle

    /// Fetches annotations from the local store. A failed read is
    /// ``AnnotationLoadState/failed`` (the list says so), never "none yet".
    public func load() async {
        do {
            annotations = try await repository.loadAnnotations(bookId: bookId, chapterId: chapterId)
            loadState = .loaded
        } catch is CancellationError {
            // The chapter closed; nothing was learned about its annotations.
        } catch {
            loadState = .failed
        }
    }

    /// Clears the published failure once the reader has seen it.
    public func dismissFailure() {
        failure = nil
    }

    // MARK: - Variant / tone sync

    /// Called whenever the reader switches depth or tone. Updates the filter
    /// used by `activeHighlights(forBlock:)` and `crossVariantInfo(forBlock:)`.
    public func updateVariantTone(variant: String, tone: String) {
        currentVariantKey = variant
        currentToneKey = tone
    }

    // MARK: - Block-level queries

    /// Returns the highlights that should be PAINTED on the given block index
    /// in the current (variant, tone) view.
    public func activeHighlights(forBlock blockIndex: Int) -> [LocalAnnotation] {
        annotations.filter {
            $0.type == "highlight"
                && anchor(for: $0)?.blockIndex == blockIndex
                && anchor(for: $0)?.variantKey == currentVariantKey
                && anchor(for: $0)?.toneKey == currentToneKey
        }
    }

    /// Info about cross-variant highlights on a block, used to render the badge.
    public struct CrossVariantInfo {
        public let count: Int
        public let variantKey: String
        public let toneKey: String
    }

    /// Returns info about highlights on `blockIndex` that live in a DIFFERENT
    /// (variant, tone) pair — used to render the cross-variant badge.
    ///
    /// Returns `nil` when there are no cross-variant highlights for this block.
    public func crossVariantInfo(forBlock blockIndex: Int) -> CrossVariantInfo? {
        let others = annotations.filter {
            $0.type == "highlight"
                && anchor(for: $0)?.blockIndex == blockIndex
                && (anchor(for: $0)?.variantKey != currentVariantKey
                    || anchor(for: $0)?.toneKey != currentToneKey)
        }
        guard let first = others.first, let a = anchor(for: first) else { return nil }
        return CrossVariantInfo(count: others.count, variantKey: a.variantKey, toneKey: a.toneKey)
    }

    /// The highlight whose colour the block shows: the most recently changed
    /// active one (CL-015), not the first one made.
    public func paintedHighlight(forBlock blockIndex: Int) -> LocalAnnotation? {
        AnnotatedBlockPaint.paintedHighlight(among: activeHighlights(forBlock: blockIndex))
    }

    /// `true` when the chapter already has a bookmark.
    public var hasBookmark: Bool {
        annotations.contains { $0.type == "bookmark" }
    }

    // MARK: - Mutations

    /// Creates a block-level highlight. Optimistically appends to `annotations`.
    public func createHighlight(
        blockIndex: Int,
        blockText: String,
        blockType: String,
        color: HighlightColor
    ) {
        let anchor = blockAnchor(blockIndex: blockIndex, blockText: blockText, blockType: blockType)
        enqueueHighlightWork { model in
            await model.performCreateHighlight(anchor: anchor, color: color)
        }
    }

    /// The block menu's colour choice (CL-015). On a block that already shows a
    /// highlight it recolours THAT row in place, so the block keeps one
    /// highlight and no second create is journaled; otherwise it creates one.
    public func chooseHighlightColour(
        _ color: HighlightColor,
        blockIndex: Int,
        blockText: String,
        blockType: String
    ) {
        enqueueHighlightWork { model in
            guard let painted = model.paintedHighlight(forBlock: blockIndex) else {
                let anchor = model.blockAnchor(blockIndex: blockIndex, blockText: blockText, blockType: blockType)
                await model.performCreateHighlight(anchor: anchor, color: color)
                return
            }
            await model.performRecolour(painted, to: color, blockIndex: blockIndex)
        }
    }

    /// Recolours one existing highlight in place; see ``chooseHighlightColour(_:blockIndex:blockText:blockType:)``.
    public func recolourHighlight(_ annotation: LocalAnnotation, to color: HighlightColor) {
        let blockIndex = anchor(for: annotation)?.blockIndex
        enqueueHighlightWork { model in
            await model.performRecolour(annotation, to: color, blockIndex: blockIndex)
        }
    }

    /// Removes every highlight the block shows, each only after its commit;
    /// stops at the first failure and shows it on the block.
    public func removeHighlights(onBlock blockIndex: Int) {
        let highlights = activeHighlights(forBlock: blockIndex)
        enqueueHighlightWork { model in
            for highlight in highlights {
                guard await model.performDelete(highlight, host: .block(blockIndex)) else { return }
            }
        }
    }

    /// Prepares the note-editor sheet for the given block, with an empty draft.
    public func beginAddingNote(blockIndex: Int, blockText: String, blockType: String) {
        pendingNoteAnchor = blockAnchor(blockIndex: blockIndex, blockText: blockText, blockType: blockType)
        noteDraft = ""
        isConfirmingNoteDiscard = false
        clearFailure(.note)
        isShowingNoteEditor = true
    }

    /// Saves `content` as the note; see ``commitNote()``.
    public func saveNote(content: String) {
        noteDraft = content
        Task { await commitNote() }
    }

    /// Commits ``noteDraft`` (CL-014). The editor closes only after the local
    /// commit returns. A failed save keeps the draft and the editor open, and
    /// publishes the failure there. Returns whether the note was saved.
    @discardableResult
    public func commitNote() async -> Bool {
        let content = noteDraft
        guard NoteDraftGuard.isDirty(content), !isSavingNote else { return false }
        isSavingNote = true
        defer { isSavingNote = false }
        do {
            let ann = try await repository.addNote(
                bookId: bookId,
                chapterId: chapterId,
                anchor: pendingNoteAnchor,
                content: content
            )
            annotations.append(ann)
            closeNoteEditor()
            return true
        } catch {
            publish(error, .note, host: .noteEditor)
            return false
        }
    }

    /// The editor's Cancel (CL-158): an empty draft closes at once; a draft
    /// with text asks first and the editor stays open.
    public func cancelNoteEditing() {
        switch NoteDraftGuard.cancelOutcome(draft: noteDraft) {
        case .close: closeNoteEditor()
        case .confirmDiscard: isConfirmingNoteDiscard = true
        }
    }

    /// The reader confirmed throwing the draft away.
    public func discardNoteDraft() {
        closeNoteEditor()
    }

    /// Whether a swipe-down may close the editor: never while it holds text
    /// or is saving it.
    public var noteEditorBlocksInteractiveDismiss: Bool {
        NoteDraftGuard.blocksInteractiveDismiss(draft: noteDraft, isSaving: isSavingNote)
    }

    private func closeNoteEditor() {
        noteDraft = ""
        pendingNoteAnchor = nil
        isConfirmingNoteDiscard = false
        clearFailure(.note)
        isShowingNoteEditor = false
    }

    /// Forwards the passage text to the "Ask about this" handler.
    public func askAbout(_ text: String) {
        onAskAboutSelection?(text)
    }

    /// Deletes an annotation from the list. The row leaves `annotations` only
    /// after the repository's local commit returns (the server delete is then
    /// SyncEngine's); a failed commit leaves it and shows the failure.
    public func deleteAnnotation(_ annotation: LocalAnnotation) {
        Task { await performDelete(annotation, host: .list) }
    }

    /// Toggles the chapter bookmark, shown only after the commit returns. A
    /// failure is published for the reader chrome (``AnnotationFailure/Host/reader``).
    public func toggleBookmark() {
        Task {
            do {
                let bm = try await repository.toggleBookmark(bookId: bookId, chapterId: chapterId)
                if let bm {
                    annotations.append(bm)
                } else {
                    annotations.removeAll { $0.type == "bookmark" }
                }
                clearFailure(.bookmark)
            } catch {
                publish(error, .bookmark, host: .reader)
            }
        }
    }

    // MARK: - Commit paths

    private func performCreateHighlight(anchor: AnnotationAnchor, color: HighlightColor) async {
        do {
            let ann = try await repository.addHighlight(
                bookId: bookId,
                chapterId: chapterId,
                anchor: anchor,
                color: color
            )
            annotations.append(ann)
            clearFailure(.highlight)
        } catch {
            publish(error, .highlight, host: .block(anchor.blockIndex))
        }
    }

    @discardableResult
    func performDelete(_ annotation: LocalAnnotation, host: AnnotationFailure.Host) async -> Bool {
        do {
            try await repository.deleteAnnotation(annotation)
            annotations.removeAll { $0.annotationId == annotation.annotationId }
            clearFailure(.delete)
            return true
        } catch {
            publish(error, .delete, host: host)
            return false
        }
    }

    @discardableResult
    func performRecolour(_ annotation: LocalAnnotation, to color: HighlightColor, blockIndex: Int?) async -> Bool {
        do {
            try await repository.recolourHighlight(annotation, to: color)
            // Most recently changed last: the block paints this row's colour.
            if let index = annotations.firstIndex(where: { $0.annotationId == annotation.annotationId }) {
                annotations.append(annotations.remove(at: index))
            }
            clearFailure(.recolour)
            return true
        } catch {
            publish(error, .recolour, host: blockIndex.map(AnnotationFailure.Host.block) ?? .list)
            return false
        }
    }

    /// Waits for every highlight write queued so far (tests and teardown).
    func settleHighlightWork() async {
        while let work = highlightWork {
            await work.value
            if highlightWork == work { return }
        }
    }

    /// Runs highlight work after the work already queued, so two quick colour
    /// choices on one block see each other's commit instead of racing.
    private func enqueueHighlightWork(_ work: @escaping @MainActor (AnnotationModel) async -> Void) {
        let previous = highlightWork
        highlightWork = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
        }
    }

    private func publish(_ error: any Error, _ action: AnnotationFailure.Action, host: AnnotationFailure.Host) {
        // A cancelled task (the chapter closed) is not the reader's failure.
        guard !(error is CancellationError) else { return }
        failure = AnnotationFailure(action: action, host: host)
    }

    private func clearFailure(_ action: AnnotationFailure.Action) {
        if failure?.action == action { failure = nil }
    }

    // MARK: - Private helpers

    /// A block-level anchor in the active (variant, tone).
    private func blockAnchor(blockIndex: Int, blockText: String, blockType: String) -> AnnotationAnchor {
        AnnotationAnchor(
            variantKey: currentVariantKey,
            toneKey: currentToneKey,
            blockIndex: blockIndex,
            blockType: blockType,
            startChar: 0,
            endChar: blockText.count,
            snippet: blockText
        )
    }

    private func anchor(for annotation: LocalAnnotation) -> AnnotationAnchor? {
        annotation.anchorJSON.flatMap { AnnotationAnchor.from(json: $0) }
    }
}

// MARK: - Load and failure state

/// Whether a chapter's annotations are known.
public enum AnnotationLoadState: Equatable, Sendable {
    /// Not read yet: unknown, not empty.
    case notLoaded
    /// Read; `annotations` is what the store holds.
    case loaded
    /// The read failed: unknown, and the list says so.
    case failed
}

/// An annotation action whose commit failed, and the surface that shows it.
public struct AnnotationFailure: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case highlight, recolour, note, bookmark, delete
    }

    /// Where the reader sees it.
    public enum Host: Equatable, Sendable {
        /// The block whose menu started it (``AnnotatedBlock``).
        case block(Int)
        /// The annotations list sheet.
        case list
        /// The note editor, which stays open with the draft.
        case noteEditor
        /// The reader chrome (the bookmark toggle). Shown by the reader host.
        case reader
    }

    public let action: Action
    public let host: Host

    public init(action: Action, host: Host) {
        self.action = action
        self.host = host
    }
}
