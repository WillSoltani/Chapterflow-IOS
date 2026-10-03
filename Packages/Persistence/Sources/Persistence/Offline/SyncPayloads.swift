import Foundation

/// Stable deterministic IDs for reader-annotation journal rows.
public enum AnnotationMutationID {
    public static func create(localAnnotationId: String) -> String {
        "annotation-create:\(localAnnotationId)"
    }

    public static func delete(localAnnotationId: String) -> String {
        "annotation-delete:\(localAnnotationId)"
    }
}

/// Stable deterministic IDs for capture-upload journal rows: one open create
/// per extension-minted capture id, however many times it is seen.
public enum CaptureMutationID {
    public static func create(captureId: String) -> String {
        "capture-create:\(captureId)"
    }

    public static func delete(captureId: String) -> String {
        "capture-delete:\(captureId)"
    }
}

/// Persistence-owned copy of the verified notebook anchor wire shape.
public struct NotebookAnchorPayload: Codable, Sendable, Equatable {
    public let variantKey: String
    public let toneKey: String
    public let blockIndex: Int
    public let blockType: String
    public let startChar: Int
    public let endChar: Int
    public let snippet: String

    public init(
        variantKey: String,
        toneKey: String,
        blockIndex: Int,
        blockType: String,
        startChar: Int,
        endChar: Int,
        snippet: String
    ) {
        self.variantKey = variantKey
        self.toneKey = toneKey
        self.blockIndex = blockIndex
        self.blockType = blockType
        self.startChar = startChar
        self.endChar = endChar
        self.snippet = snippet
    }
}

/// Payload for ``MutationKind/notebookWrite`` (notes and bookmarks).
///
/// A create is sent as a W1 first-class entry: a reader note or bookmark carries
/// the integer ``chapterNumber`` of the chapter it was made in, resolved from the
/// account's cache, and a row without one is HELD (never guessed, never sent as a
/// book-level note). A note about the whole book sets ``isBookLevel`` and goes
/// out with `"chapterNumber": null`. Every field added after the base build is
/// optional with a default, so rows written before it still decode.
public struct NotebookWritePayload: Codable, Sendable, Equatable {
    /// Non-nil means update the existing entry; nil means create new.
    public let entryId: String?
    /// Local reader row reconciled after a create. Nil for legacy/non-reader producers.
    public let localAnnotationId: String?
    public let bookId: String
    public let chapterId: String
    /// `note` or `bookmark`.
    public let type: String
    public let content: String?
    public let quote: String?
    public let color: String?
    public let anchor: NotebookAnchorPayload?
    /// The integer chapter of a reader create; `nil` = unknown (the row is held).
    public let chapterNumber: Int?
    /// A note's tags (e.g. `["ai-answer"]`).
    public let tags: [String]?
    /// `true` only for a note about the whole book (Ask's "Save to Notebook").
    public let isBookLevel: Bool?

    public init(
        entryId: String? = nil,
        localAnnotationId: String? = nil,
        bookId: String,
        chapterId: String,
        type: String,
        content: String? = nil,
        quote: String? = nil,
        color: String? = nil,
        anchor: NotebookAnchorPayload? = nil,
        chapterNumber: Int? = nil,
        tags: [String]? = nil,
        isBookLevel: Bool? = nil
    ) {
        self.entryId = entryId
        self.localAnnotationId = localAnnotationId
        self.bookId = bookId
        self.chapterId = chapterId
        self.type = type
        self.content = content
        self.quote = quote
        self.color = color
        self.anchor = anchor
        self.chapterNumber = chapterNumber
        self.tags = tags
        self.isBookLevel = isBookLevel
    }
}

/// Payload for a capture upload, journaled as ``MutationKind/notebookWrite``
/// with `type == "capture"` (the dispatch is the same notebook POST, so no new
/// kind). Keyed by the extension-minted ``captureId``; see ``CaptureMutationID``.
public struct NotebookCaptureWritePayload: Codable, Sendable, Equatable {
    /// Always `"capture"`: the discriminator dispatch reads first.
    public let type: String
    public let captureId: String
    /// `text`, `link` or `askQuery`.
    public let kind: String
    public let content: String
    public let userNote: String?
    public let sourceTitle: String?
    public let sourceURL: String?
    public let capturedAt: Date

    public init(
        captureId: String,
        kind: String,
        content: String,
        userNote: String? = nil,
        sourceTitle: String? = nil,
        sourceURL: String? = nil,
        capturedAt: Date
    ) {
        self.type = "capture"
        self.captureId = captureId
        self.kind = kind
        self.content = content
        self.userNote = userNote
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.capturedAt = capturedAt
    }
}

/// Payload for ``MutationKind/highlightWrite``.
public struct HighlightWritePayload: Codable, Sendable, Equatable {
    /// Non-nil means update the existing entry; nil means create new.
    public let entryId: String?
    /// Local reader row reconciled after a create. Nil for legacy/non-reader producers.
    public let localAnnotationId: String?
    public let bookId: String
    public let chapterId: String
    public let variantKey: String
    public let toneKey: String
    public let blockIndex: Int
    public let blockType: String
    public let startChar: Int
    public let endChar: Int
    public let snippet: String
    public let color: String
    /// The integer chapter the highlight was made in, resolved from the
    /// account's cache; `nil` = unknown (the create is held). Optional so rows
    /// written before it still decode.
    public let chapterNumber: Int?

    public init(
        entryId: String? = nil,
        localAnnotationId: String? = nil,
        bookId: String,
        chapterId: String,
        variantKey: String,
        toneKey: String,
        blockIndex: Int,
        blockType: String,
        startChar: Int,
        endChar: Int,
        snippet: String,
        color: String,
        chapterNumber: Int? = nil
    ) {
        self.entryId = entryId
        self.localAnnotationId = localAnnotationId
        self.bookId = bookId
        self.chapterId = chapterId
        self.variantKey = variantKey
        self.toneKey = toneKey
        self.blockIndex = blockIndex
        self.blockType = blockType
        self.startChar = startChar
        self.endChar = endChar
        self.snippet = snippet
        self.color = color
        self.chapterNumber = chapterNumber
    }
}

/// Payload for ``MutationKind/readingSettings``.
///
/// Mirrors the editable reading-preference fields sent to `PATCH /book/me/settings`.
/// Every field is optional so absent keys leave the corresponding server value
/// unchanged (RF2 forward compatibility) and the payload round-trips losslessly
/// through JSON when replayed verbatim by the SyncEngine.
public struct ReadingSettingsPayload: Codable, Sendable, Equatable {
    public let defaultDepth: String?
    public let readingTone: String?
    public let fontScale: Double?
    public let audioSpeed: Double?

    public init(
        defaultDepth: String? = nil,
        readingTone: String? = nil,
        fontScale: Double? = nil,
        audioSpeed: Double? = nil
    ) {
        self.defaultDepth = defaultDepth
        self.readingTone = readingTone
        self.fontScale = fontScale
        self.audioSpeed = audioSpeed
    }
}

/// Payload for ``MutationKind/notebookDelete``.
///
/// A reader delete names the local annotation it tombstones. A delete of a
/// server entry the device holds no annotation for (a Notebook-screen entry, a
/// capture) carries only ``serverEntryId`` — never a made-up local id.
public struct NotebookDeletePayload: Codable, Sendable, Equatable {
    public let localAnnotationId: String?
    public let serverEntryId: String

    public init(localAnnotationId: String?, serverEntryId: String) {
        self.localAnnotationId = localAnnotationId
        self.serverEntryId = serverEntryId
    }

    /// A delete of a server entry with no local annotation row.
    public init(serverEntryId: String) {
        self.init(localAnnotationId: nil, serverEntryId: serverEntryId)
    }
}
