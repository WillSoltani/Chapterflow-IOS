import Foundation

// MARK: - Deployed notebook contract
//
// `/book/me/notebook` is a single collection route. There is NO
// `/book/me/notebook/{entryId}` route in the deployed app, and the collection
// route creates and patches HIGHLIGHTS only.
//
// Evidence — `app/app/api/book/me/notebook/route.ts` @ ef6f6a7ee:
//  - 192-218  POST   → `{ entry: NotebookEntry }` with HTTP 201
//  - 220-237  PATCH  → `highlightId` read from the request BODY
//  - 239-253  DELETE → id read from `?id=` (or `?highlightId=`)
// and `app/app/api/book/_lib/notebook-highlights-core.ts`:
//  - 178-195  create requires `bookId`, integer `chapterNumber`, `color`,
//             top-level `snippet`, and `anchor`; a present `type` must be
//             `"highlight"` (400 `unsupported_type` otherwise)
//  - 110-127  anchor keys are `variant`, `tone`, `blockType`, `blockIndex`,
//             `startChar`, `endChar`; every other key is dropped
//  - 208-221  patch accepts only `color` / `snippet` / `anchor`, and rejects a
//             body carrying none of them (400 `invalid_input`)
//  - 224-240  the projected entry id is namespaced: `"highlight:<uuid>"`

/// A notebook mutation the deployed routes cannot serve.
///
/// Raised by the endpoint factories themselves (``Endpoints/postNotebookEntry(_:)``
/// and ``Endpoints/patchNotebookEntry(entryId:body:)``) so that NO caller —
/// durable or presentational — can put a request on the wire that the deployed
/// validator is guaranteed to reject. Callers owning a durable write turn it
/// into a held row; presentation callers surface it as a failure. Nothing is
/// ever reported as applied on the strength of a certain 400.
public enum NotebookContractError: Error, Equatable, Sendable {
    /// The deployed create route only accepts highlights; notes and bookmarks
    /// have no server-side create route
    /// (`notebook-highlights-core.ts:178-185`).
    case unsupportedEntryType(String)
    /// The create carries no integer `chapterNumber`. `requireChapterNumber`
    /// rejects an absent or non-numeric value with 400 `invalid_input`
    /// (`notebook-highlights-core.ts:156-161,186-194`), and the native
    /// annotation journal stores only an opaque string `chapterId`, so there is
    /// nothing truthful to substitute.
    case missingChapterNumber
    /// The patch carries no field the deployed route can apply — it updates only
    /// `color`, `snippet`, and `anchor` (`notebook-highlights-core.ts:208-221`).
    case unsupportedUpdateFields
}

/// Identity helpers for notebook entries.
public enum NotebookEntryID {
    /// The namespace `GET`/`POST` project onto highlight entry ids.
    public static let highlightPrefix = "highlight:"

    /// The bare `highlightId` the highlight routes key on.
    ///
    /// `GET`/`POST /me/notebook` return `id = "highlight:<uuid>"`, but
    /// `DELETE ?id=` and `PATCH { highlightId }` resolve the raw stored id
    /// (`notebook-highlight-repo` keys on `highlightId`). Passing the namespaced
    /// form through unchanged silently addresses a row that does not exist.
    public static func bareHighlightId(_ entryId: String) -> String {
        guard entryId.hasPrefix(highlightPrefix) else { return entryId }
        return String(entryId.dropFirst(highlightPrefix.count))
    }

    /// Whether the deployed mutation routes can address this entry at all.
    ///
    /// `POST`/`PATCH`/`DELETE /book/me/notebook` operate on the highlight table
    /// only (`notebook-highlight-repo.ts`). The other entry types the GET
    /// projects — notes, bookmarks, and commitments — are derived from
    /// chapter-state and commitment rows and have no mutation route here, so a
    /// `DELETE ?id=<note id>` resolves no highlight and answers 404
    /// (`notebook-highlight-repo.ts:139-158`).
    ///
    /// Callers use this to tell a write the route CAN serve (send it) from one it
    /// structurally cannot (refuse it honestly, hold the intent), instead of
    /// spending guaranteed-404 requests on the reader's battery.
    public static func isHighlight(_ entryId: String) -> Bool {
        entryId.hasPrefix(highlightPrefix)
    }
}

// MARK: - Create

/// Request body for `POST /book/me/notebook`.
///
/// Only the keys the deployed create route reads are encoded. `chapterId` and
/// `content` are producer-side context: the route has no such fields, and a
/// note's text has no create route at all.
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

    public let bookId: String
    /// Native string chapter identity. Producer context only — never encoded.
    public let chapterId: String
    /// The integer chapter the deployed create route requires.
    public let chapterNumber: Int?
    /// "highlight" | "note" | "bookmark". Only "highlight" is servable.
    public let type: String
    /// The single entry type the deployed create route accepts
    /// (`notebook-highlights-core.ts:178-185`).
    public static let servableType = "highlight"
    /// User-written text (notes only). Producer context only — never encoded.
    public let content: String?
    /// The selected passage. Required by the deployed route as a top-level key.
    public let snippet: String?
    /// The highlight colour raw value (e.g. "yellow").
    public let color: String?
    /// Where in the chapter the annotation was made.
    public let anchor: Anchor?

    public init(
        bookId: String,
        chapterId: String,
        chapterNumber: Int? = nil,
        type: String,
        content: String? = nil,
        snippet: String? = nil,
        color: String? = nil,
        anchor: Anchor? = nil
    ) {
        self.bookId = bookId
        self.chapterId = chapterId
        self.chapterNumber = chapterNumber
        self.type = type
        self.content = content
        self.snippet = snippet
        self.color = color
        self.anchor = anchor
    }

    enum CodingKeys: String, CodingKey {
        case bookId, chapterNumber, type, snippet, color, anchor
    }
}

/// A notebook entry as the deployed routes project it.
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

/// Response from `POST /book/me/notebook` — `{ entry }`, HTTP 201.
public struct NotebookCreateResponse: Decodable, Sendable {
    public let entry: NotebookWireEntry

    /// The bare id later DELETE/PATCH calls key on.
    public var highlightId: String { NotebookEntryID.bareHighlightId(entry.id) }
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
/// `content` and `tags` are retained for producers that still express note edits
/// that way, but the deployed route cannot apply them — see
/// ``NotebookContractError/unsupportedUpdateFields``. Only `color`, `snippet`,
/// and `anchor` reach the wire.
public struct NotebookUpdateRequest: Sendable {
    /// Note text. No deployed route accepts it — never encoded.
    public let content: String?
    /// Tag list. No deployed route accepts it — never encoded.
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

    /// Whether the patch carries at least one field the deployed route applies.
    public var hasServerApplicableFields: Bool {
        color != nil || snippet != nil || anchor != nil
    }
}

/// The wire body of `PATCH /book/me/notebook`: the id travels in the body.
struct NotebookUpdateWireBody: Encodable, Sendable {
    let highlightId: String
    let color: String?
    let snippet: String?
    let anchor: NotebookEntryRequest.Anchor?
}

/// Response from `PATCH /book/me/notebook` — the updated entry.
public struct NotebookUpdateResponse: Decodable, Sendable {
    public let entry: NotebookWireEntry

    /// The bare id later DELETE/PATCH calls key on.
    public var highlightId: String { NotebookEntryID.bareHighlightId(entry.id) }
}
