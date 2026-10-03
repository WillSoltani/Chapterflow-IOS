import Foundation

// MARK: - Notebook contract
//
// `/book/me/notebook` is a single collection route (GET/POST/PATCH/DELETE);
// there is no `/book/me/notebook/{entryId}` route.
//
// Deployed (`ef6f6a7ee`) `app/app/api/book/me/notebook/route.ts` creates and
// patches HIGHLIGHTS only. W1-BE-NOTEBOOK (BACKEND=e37a8b2, the same route plus
// `_lib/notebook-entries-core.ts`) adds first-class entries:
//  - POST dispatches on `type` (`parseNotebookCreateInput`, 324-344): absent or
//    "highlight" → the highlight parser (bookId, integer chapterNumber, color,
//    top-level snippet, anchor); "note" → bookId, content, tags, chapterNumber
//    integer or null (book-level), optional snippet/color/anchor; "bookmark" →
//    bookId, integer chapterNumber, optional snippet/anchor; "capture" →
//    captureId, kind, content, capturedAt, optional userNote/sourceTitle/
//    sourceURL, bookId/chapterNumber null. Anything else → 400 unsupported_type.
//  - PATCH classifies the body `id` (`classifyNotebookEntryId`, 410-438): a
//    `note:<uuid>` takes content/tags; a bare or `highlight:` id takes
//    color/snippet/anchor as `highlightId`; bookmark/capture ids answer 400
//    unsupported_update, derived ids 409 entry_read_only.
//  - DELETE `?id=` takes a bare highlight id or a verbatim first-class id.
// Anchor keys are `variant`, `tone`, `blockType`, `blockIndex`, `startChar`,
// `endChar` (`notebook-highlights-core.ts:110-127`).

/// A notebook mutation the notebook routes cannot serve.
///
/// Raised by the endpoint factories themselves (``Endpoints/postNotebookEntry(_:)``
/// and ``Endpoints/patchNotebookEntry(entryId:body:)``) so that NO caller —
/// durable or presentational — can put a request on the wire that the server's
/// validator is guaranteed to reject. Callers owning a durable write turn it
/// into a held row; presentation callers surface it as a failure. Nothing is
/// ever reported as applied on the strength of a certain 4xx.
public enum NotebookContractError: Error, Equatable, Sendable {
    /// The create `type` is none of highlight, note, bookmark or capture
    /// (400 `unsupported_type`).
    case unsupportedEntryType(String)
    /// A highlight or bookmark with no integer `chapterNumber`, or a note that is
    /// neither in a chapter nor explicitly book-level. The number is never
    /// guessed: a reader annotation whose chapter is unknown is held, and `null`
    /// on the wire would mean "book-level", which it is not.
    case missingChapterNumber
    /// The patch carries nothing the addressed entry can apply: a highlight takes
    /// only color/snippet/anchor, a first-class note only content/tags, and
    /// bookmark, capture and derived entries take no edit at all.
    case unsupportedUpdateFields
}

/// Identity helpers for notebook entries.
public enum NotebookEntryID {
    /// The namespace `GET`/`POST` project onto highlight entry ids.
    public static let highlightPrefix = "highlight:"

    /// The id DELETE `?id=` and PATCH `highlightId` key a highlight on.
    ///
    /// `GET`/`POST /me/notebook` return `id = "highlight:<uuid>"`, but the
    /// highlight routes resolve the raw stored id. Only `highlight:` is stripped:
    /// `note:`/`bookmark:`/`capture:` ids (first-class or derived) go verbatim.
    public static func bareHighlightId(_ entryId: String) -> String {
        guard entryId.hasPrefix(highlightPrefix) else { return entryId }
        return String(entryId.dropFirst(highlightPrefix.count))
    }

    /// Whether the id names a highlight (namespaced). Bare ids are highlights too
    /// on the wire, but callers that hold a server entry id always hold this form.
    public static func isHighlight(_ entryId: String) -> Bool {
        entryId.hasPrefix(highlightPrefix)
    }

    /// Whether the id names a first-class note (`note:<uuid>`): exactly one `:`.
    /// Derived notes (`note:<bookId>:<n>`) are projections and read-only.
    public static func isFirstClassNote(_ entryId: String) -> Bool {
        guard entryId.hasPrefix("note:") else { return false }
        let rest = entryId.dropFirst("note:".count)
        return !rest.isEmpty && !rest.contains(":")
    }

    /// Whether PATCH `highlightId` can address the id: a bare id or `highlight:<id>`.
    static func isAddressableHighlight(_ entryId: String) -> Bool {
        let bare = bareHighlightId(entryId)
        return !bare.isEmpty && !bare.contains(":")
    }
}

// MARK: - Create

/// Request body for `POST /book/me/notebook`.
///
/// Encodes, per `type`, exactly the keys that type's W1 parser reads (see the
/// contract notes above). `chapterId` is producer context and never encoded; a
/// highlight's body is the deployed one, unchanged.
public struct NotebookEntryRequest: Encodable, Sendable {

    /// Anchor payload describing where in the chapter the annotation lives.
    ///
    /// The public property names keep the native vocabulary (`variantKey` /
    /// `toneKey`); the wire keys are the backend's (`variant` / `tone`). The
    /// selected text is NOT nested here — the route takes a top-level `snippet`
    /// and drops unknown anchor keys.
    public struct Anchor: Encodable, Sendable, Equatable {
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

        enum CodingKeys: String, CodingKey {
            case variant, tone, blockType, blockIndex, startChar, endChar
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(variantKey, forKey: .variant)
            try container.encode(toneKey, forKey: .tone)
            try container.encode(blockType, forKey: .blockType)
            try container.encode(blockIndex, forKey: .blockIndex)
            try container.encode(startChar, forKey: .startChar)
            try container.encode(endChar, forKey: .endChar)
        }
    }

    /// A Share/Action capture (`parseCaptureCreateInput`). Keys mirror the
    /// extension's `ImportedCapture`: `id → captureId`, `text → content`.
    public struct Capture: Sendable, Equatable {
        public let captureId: String
        /// `text`, `link` or `askQuery`.
        public let kind: String
        public let content: String
        public let userNote: String?
        public let sourceTitle: String?
        public let sourceURL: String?
        /// Sent as ISO-8601 UTC with milliseconds.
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
            self.captureId = captureId
            self.kind = kind
            self.content = content
            self.userNote = userNote
            self.sourceTitle = sourceTitle
            self.sourceURL = sourceURL
            self.capturedAt = capturedAt
        }
    }

    public let bookId: String
    /// Native string chapter identity. Producer context only — never encoded.
    public let chapterId: String
    /// The integer chapter. Required for highlights and bookmarks, and for a
    /// note unless ``isBookLevel``.
    public let chapterNumber: Int?
    /// "highlight" | "note" | "bookmark" | "capture".
    public let type: String
    /// The type the deployed (`ef6f6a7ee`) create route serves; kept for the
    /// highlight producers that name it.
    public static let servableType = "highlight"
    /// A note's text. Encoded for notes only.
    public let content: String?
    /// The selected passage, as the top-level `snippet`.
    public let snippet: String?
    /// The highlight colour raw value (e.g. "yellow"); highlights and notes.
    public let color: String?
    /// Where in the chapter the annotation was made.
    public let anchor: Anchor?
    /// A note's tags; encoded for notes only (`[]` when nil).
    public let tags: [String]?
    /// A note about the whole book: encoded as `"chapterNumber": null`. Never set
    /// for a reader annotation whose chapter is merely unknown.
    public let isBookLevel: Bool
    /// The capture, for `type == "capture"`.
    public let capture: Capture?

    public init(
        bookId: String,
        chapterId: String,
        chapterNumber: Int? = nil,
        type: String,
        content: String? = nil,
        snippet: String? = nil,
        color: String? = nil,
        anchor: Anchor? = nil,
        tags: [String]? = nil,
        isBookLevel: Bool = false
    ) {
        self.bookId = bookId
        self.chapterId = chapterId
        self.chapterNumber = chapterNumber
        self.type = type
        self.content = content
        self.snippet = snippet
        self.color = color
        self.anchor = anchor
        self.tags = tags
        self.isBookLevel = isBookLevel
        self.capture = nil
    }

    private init(capture: Capture) {
        self.bookId = ""
        self.chapterId = ""
        self.chapterNumber = nil
        self.type = "capture"
        self.content = capture.content
        self.snippet = nil
        self.color = nil
        self.anchor = nil
        self.tags = nil
        self.isBookLevel = false
        self.capture = capture
    }

    /// A capture create (no book, no chapter).
    public static func capture(_ capture: Capture) -> NotebookEntryRequest {
        NotebookEntryRequest(capture: capture)
    }

    /// The refusal the factory raises before transport, or `nil` when the body
    /// is one the create route accepts.
    var contractError: NotebookContractError? {
        switch type {
        case "highlight", "bookmark":
            return chapterNumber == nil ? .missingChapterNumber : nil
        case "note":
            return chapterNumber == nil && !isBookLevel ? .missingChapterNumber : nil
        case "capture":
            return capture == nil ? .unsupportedEntryType(type) : nil
        default:
            return .unsupportedEntryType(type)
        }
    }

    enum CodingKeys: String, CodingKey {
        case bookId, chapterNumber, type, snippet, color, anchor, content, tags
        case captureId, kind, userNote, sourceTitle, sourceURL, capturedAt
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch type {
        case "capture":
            guard let capture else { return }
            try c.encode(type, forKey: .type)
            try c.encode(capture.captureId, forKey: .captureId)
            try c.encode(capture.kind, forKey: .kind)
            try c.encode(capture.content, forKey: .content)
            try c.encodeIfPresent(capture.userNote, forKey: .userNote)
            try c.encodeIfPresent(capture.sourceTitle, forKey: .sourceTitle)
            try c.encodeIfPresent(capture.sourceURL, forKey: .sourceURL)
            try c.encode(
                Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(capture.capturedAt),
                forKey: .capturedAt
            )
            try c.encodeNil(forKey: .bookId)
            try c.encodeNil(forKey: .chapterNumber)
        case "note":
            try c.encode(type, forKey: .type)
            try c.encode(bookId, forKey: .bookId)
            if let chapterNumber, !isBookLevel {
                try c.encode(chapterNumber, forKey: .chapterNumber)
            } else {
                try c.encodeNil(forKey: .chapterNumber)
            }
            try c.encodeIfPresent(content, forKey: .content)
            try c.encode(tags ?? [], forKey: .tags)
            try c.encodeIfPresent(snippet, forKey: .snippet)
            try c.encodeIfPresent(color, forKey: .color)
            try c.encodeIfPresent(anchor, forKey: .anchor)
        case "bookmark":
            try c.encode(type, forKey: .type)
            try c.encode(bookId, forKey: .bookId)
            try c.encodeIfPresent(chapterNumber, forKey: .chapterNumber)
            try c.encodeIfPresent(snippet, forKey: .snippet)
            try c.encodeIfPresent(anchor, forKey: .anchor)
        default:
            // The deployed highlight body, unchanged.
            try c.encode(bookId, forKey: .bookId)
            try c.encodeIfPresent(chapterNumber, forKey: .chapterNumber)
            try c.encode(type, forKey: .type)
            try c.encodeIfPresent(snippet, forKey: .snippet)
            try c.encodeIfPresent(color, forKey: .color)
            try c.encodeIfPresent(anchor, forKey: .anchor)
        }
    }
}

/// A notebook entry as the notebook routes project it.
///
/// Only `id` is required: the projection is stable but the surrounding fields
/// are presentation data, and a missing one must not fail a successful write.
public struct NotebookWireEntry: Decodable, Sendable, Equatable {
    public let id: String
    public let type: String?
    public let bookId: String?
    public let chapterNumber: Int?
    public let content: String?
    public let snippet: String?
    public let color: String?
    public let createdAt: String?
}

/// Response from `POST /book/me/notebook` — `{ entry }`: 201 for a create, 200
/// for a bookmark or capture the account already holds. Both confirm the entry.
public struct NotebookCreateResponse: Decodable, Sendable {
    public let entry: NotebookWireEntry

    /// The id later DELETE/PATCH calls key on: a highlight's bare id, or a
    /// first-class `note:`/`bookmark:`/`capture:` id verbatim.
    public var storedEntryId: String { NotebookEntryID.bareHighlightId(entry.id) }

    /// The same as ``storedEntryId``; named for the highlight-only route.
    public var highlightId: String { storedEntryId }
}

/// Response from `DELETE /book/me/notebook` — `{ deleted: true }`.
public struct NotebookDeleteResponse: Codable, Sendable {
    public let deleted: Bool?

    public init(deleted: Bool? = nil) {
        self.deleted = deleted
    }
}

// MARK: - Update

/// Partial update for `PATCH /book/me/notebook`.
///
/// What reaches the wire depends on the addressed entry (see
/// ``Endpoints/patchNotebookEntry(entryId:body:)``): `content` / `tags` for a
/// first-class note, `color` / `snippet` / `anchor` for a highlight.
public struct NotebookUpdateRequest: Sendable {
    /// Note text (first-class notes only).
    public let content: String?
    /// Tag list (first-class notes only).
    public let tags: [String]?
    public let color: String?
    public let snippet: String?
    public let anchor: NotebookEntryRequest.Anchor?

    public init(
        content: String? = nil,
        tags: [String]? = nil,
        color: String? = nil,
        snippet: String? = nil,
        anchor: NotebookEntryRequest.Anchor? = nil
    ) {
        self.content = content
        self.tags = tags
        self.color = color
        self.snippet = snippet
        self.anchor = anchor
    }

    /// Whether the patch carries at least one field a HIGHLIGHT applies.
    public var hasServerApplicableFields: Bool {
        color != nil || snippet != nil || anchor != nil
    }

    /// Whether the patch carries at least one field a first-class NOTE applies.
    public var hasNoteFields: Bool {
        content != nil || tags != nil
    }
}

/// The wire body of `PATCH /book/me/notebook`; the id travels in the body.
///
/// Exactly one of two shapes: `{ id, content?, tags? }` for a first-class note
/// (`parseNoteUpdateInput`), or the deployed `{ highlightId, color?, snippet?,
/// anchor? }` for a highlight. `nil` when the addressed entry can apply nothing
/// in the request (a bookmark, capture or derived id, or no applicable field).
struct NotebookUpdateWireBody: Encodable, Sendable {
    let id: String?
    let content: String?
    let tags: [String]?
    let highlightId: String?
    let color: String?
    let snippet: String?
    let anchor: NotebookEntryRequest.Anchor?

    init?(entryId: String, body: NotebookUpdateRequest) {
        if NotebookEntryID.isFirstClassNote(entryId), body.hasNoteFields {
            (id, content, tags) = (entryId, body.content, body.tags)
            (highlightId, color, snippet, anchor) = (nil, nil, nil, nil)
        } else if NotebookEntryID.isAddressableHighlight(entryId), body.hasServerApplicableFields {
            (id, content, tags) = (nil, nil, nil)
            highlightId = NotebookEntryID.bareHighlightId(entryId)
            (color, snippet, anchor) = (body.color, body.snippet, body.anchor)
        } else {
            return nil
        }
    }
}

/// Response from `PATCH /book/me/notebook` — the updated entry.
public struct NotebookUpdateResponse: Decodable, Sendable {
    public let entry: NotebookWireEntry

    /// The bare id later DELETE/PATCH calls key on.
    public var highlightId: String { NotebookEntryID.bareHighlightId(entry.id) }
}
