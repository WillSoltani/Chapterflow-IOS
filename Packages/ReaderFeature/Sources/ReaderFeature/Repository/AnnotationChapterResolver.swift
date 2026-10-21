import Foundation
import Persistence
import SwiftData

/// The chapter a reader annotation was made in, as the integer the notebook
/// contract requires (CL-001, W3-NOTEBOOK Invariants 1-2).
///
/// A thin seam over Persistence's ``NotebookChapterNumberResolver``, the ONE
/// implementation SyncEngine's held-row re-arm also uses: the account's own
/// `CachedChapter` row first, then its `CachedManifest`, never a number parsed
/// out of the `chapterId` string. It is read with the repository's context, in
/// the same transaction that journals the create.
///
/// `nil` is "unknown", not "book-level": the create is journaled without a
/// number, refused before transport, held and counted, and re-armed by
/// SyncEngine once the chapter is cached. A cache that cannot be read is also
/// unknown, so a read failure holds the create instead of guessing or failing it.
struct AnnotationChapterResolver {
    let accountID: String

    func chapterNumber(bookId: String, chapterId: String, in context: ModelContext) -> Int? {
        try? NotebookChapterNumberResolver.chapterNumber(
            userId: accountID, bookId: bookId, chapterId: chapterId, in: context
        )
    }
}

// MARK: - What a reader create journals

extension LocalAnnotation {
    /// This highlight row as a write payload, rebuilt from its stored anchor:
    /// the shape a recolour `PATCH` carries once the create's journal row is
    /// gone. `nil` for a row that is not a highlight or lacks an anchor or colour.
    func highlightPayload() -> HighlightWritePayload? {
        guard type == "highlight", let colorRaw,
              let anchor = anchorJSON.flatMap(AnnotationAnchor.from(json:)) else { return nil }
        return HighlightWritePayload(
            localAnnotationId: annotationId,
            bookId: bookId,
            chapterId: chapterId,
            variantKey: anchor.variantKey,
            toneKey: anchor.toneKey,
            blockIndex: anchor.blockIndex,
            blockType: anchor.blockType,
            startChar: anchor.startChar,
            endChar: anchor.endChar,
            snippet: anchor.snippet,
            color: colorRaw
        )
    }
}

enum AnnotationCreatePayload {
    case notebook(NotebookWritePayload)
    case highlight(HighlightWritePayload)

    init?(request: LegacyAnnotationUploadRequest, annotation: LocalAnnotation) {
        switch request.type {
        case "highlight":
            guard let anchor = request.anchor, let color = request.color else { return nil }
            self = .highlight(HighlightWritePayload(
                localAnnotationId: annotation.annotationId,
                bookId: request.bookId,
                chapterId: request.chapterId,
                variantKey: anchor.variantKey,
                toneKey: anchor.toneKey,
                blockIndex: anchor.blockIndex,
                blockType: anchor.blockType,
                startChar: anchor.startChar,
                endChar: anchor.endChar,
                snippet: anchor.snippet,
                color: color
            ))
        case "note", "bookmark":
            self = .notebook(NotebookWritePayload(
                localAnnotationId: annotation.annotationId,
                bookId: request.bookId,
                chapterId: request.chapterId,
                type: request.type,
                content: request.content,
                quote: request.quote,
                color: request.color,
                anchor: request.anchor.map(NotebookAnchorPayload.init)
            ))
        default:
            return nil
        }
    }

    func makeMutation(mutationID: String, accountID: String) throws -> PendingMutation {
        switch self {
        case .notebook(let payload):
            return try PendingMutation.make(
                mutationId: mutationID,
                userId: accountID,
                kind: .notebookWrite,
                payload: payload
            )
        case .highlight(let payload):
            return try PendingMutation.make(
                mutationId: mutationID,
                userId: accountID,
                kind: .highlightWrite,
                payload: payload
            )
        }
    }

    func matches(_ mutation: PendingMutation, accountID: String) -> Bool {
        guard mutation.userId == accountID else { return false }
        switch self {
        case .notebook(let payload):
            return mutation.kind == .notebookWrite
                && (try? mutation.decodePayload(as: NotebookWritePayload.self)) == payload
        case .highlight(let payload):
            return mutation.kind == .highlightWrite
                && (try? mutation.decodePayload(as: HighlightWritePayload.self)) == payload
        }
    }
}

extension NotebookAnchorPayload {
    init(_ anchor: AnnotationAnchor) {
        self.init(
            variantKey: anchor.variantKey,
            toneKey: anchor.toneKey,
            blockIndex: anchor.blockIndex,
            blockType: anchor.blockType,
            startChar: anchor.startChar,
            endChar: anchor.endChar,
            snippet: anchor.snippet
        )
    }

    init(_ anchor: LegacyAnnotationUploadRequest.Anchor) {
        self.init(
            variantKey: anchor.variantKey,
            toneKey: anchor.toneKey,
            blockIndex: anchor.blockIndex,
            blockType: anchor.blockType,
            startChar: anchor.startChar,
            endChar: anchor.endChar,
            snippet: anchor.snippet
        )
    }
}
