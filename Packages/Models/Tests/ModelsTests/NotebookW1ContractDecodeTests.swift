import Foundation
import Testing
@testable import Models

/// W3-NOTEBOOK (CR2-persistence-schema-and-data-actors-06, CL-001 decode half) —
/// `NotebookEntry` / `NotebookResponse` read what the routes actually send.
///
/// W1-BE-NOTEBOOK fixtures are copied verbatim from the backend contract at
/// BACKEND=e37a8b2602c38dc461b45952c39a3bb71e2e9e05,
/// `app/app/api/book/_contracts/native-contract-registry.ts`, produced there by
/// executing the serializers (W1 Invariant 26):
/// - `notebook.post:success` (registry lines 638-648, `notebookEntryItemToNotebookEntry`);
/// - `notebook.get:success` (registry lines 650-684, `buildFirstClassNotebookEntries`
///   paginated by `paginateArray(…, { limit: 500 })`).
/// The deployed highlight projection is `_lib/notebook-highlights-core.ts:224-241`
/// at `ef6f6a7ee` (no `quote`, no `updatedAt`, no `mutable`). The capture entry
/// has no registry fixture; it is the W1-BE-NOTEBOOK brief's capture entry shape.
@Suite("NotebookEntry — W1-BE-NOTEBOOK contract decode")
struct NotebookW1ContractDecodeTests {

    private static let postSuccess = #"""
    {"entry":{"id":"note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a","type":"note","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":3,"chapterTitle":"The Habit Loop","content":"Make the cue obvious.","tags":["ai-answer"],"createdAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z","snippet":"The cue triggers the brain","color":"yellow","anchor":{"variant":"standard","tone":"direct","blockType":"paragraph","blockIndex":2,"startChar":10,"endChar":42},"mutable":true}}
    """#

    private static let getSuccess = #"""
    {"entries":[{"id":"note:0b7d4c3e-8a91-4f6b-a2d5-3c4e5f6a7b8c","type":"note","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":null,"chapterTitle":null,"content":"Habits are the compound interest of self-improvement.","tags":["ai-answer"],"createdAt":"2026-10-02T08:00:00.000Z","updatedAt":"2026-10-02T08:00:00.000Z","mutable":true},{"id":"bookmark:9e8d7c6b-5a49-4382-b1a0-f9e8d7c6b5a4","type":"bookmark","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":3,"chapterTitle":"The Habit Loop","content":"The cue triggers the brain","tags":[],"createdAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z","snippet":"The cue triggers the brain","mutable":true}],"items":[{"id":"note:0b7d4c3e-8a91-4f6b-a2d5-3c4e5f6a7b8c","type":"note","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":null,"chapterTitle":null,"content":"Habits are the compound interest of self-improvement.","tags":["ai-answer"],"createdAt":"2026-10-02T08:00:00.000Z","updatedAt":"2026-10-02T08:00:00.000Z","mutable":true},{"id":"bookmark:9e8d7c6b-5a49-4382-b1a0-f9e8d7c6b5a4","type":"bookmark","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":3,"chapterTitle":"The Habit Loop","content":"The cue triggers the brain","tags":[],"createdAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z","snippet":"The cue triggers the brain","mutable":true}],"totalCount":2,"nextCursor":null,"hasMore":false}
    """#

    private static let deployedHighlight = #"""
    {"id":"highlight:7a1b","type":"highlight","bookId":"atomic-habits","bookTitle":"Atomic Habits","chapterNumber":2,"chapterTitle":"Chapter 2","content":"a quoted passage","tags":[],"createdAt":"2026-07-09T10:00:00.000Z","color":"green","snippet":"a quoted passage","anchor":{"variant":"standard","tone":"direct","blockType":"paragraph","blockIndex":1,"startChar":0,"endChar":16}}
    """#

    private static let captureEntry = #"""
    {"id":"capture:3f2504e0-4f89-41d3-9a0c-0305e82c3301","type":"capture","bookId":null,"bookTitle":null,"chapterNumber":null,"chapterTitle":null,"content":"A line worth keeping","tags":[],"createdAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z","kind":"text","capturedAt":"2026-10-01T11:58:00.000Z","mutable":true}
    """#

    private struct Envelope: Decodable { let entry: NotebookEntry }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder.chapterFlow.decode(type, from: Data(json.utf8))
    }

    @Test("notebook.post:success decodes a first-class note: snippet is the quote, mutable is known true")
    func postSuccessDecodes() throws {
        let entry = try decode(Envelope.self, Self.postSuccess).entry
        #expect(entry.entryId == "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a")
        #expect(entry.type == .note)
        #expect(entry.content == "Make the cue obvious.")
        #expect(entry.quote == "The cue triggers the brain")
        #expect(entry.chapterNumber == 3)
        #expect(entry.tags == ["ai-answer"])
        #expect(entry.mutable == true)
        #expect(entry.updatedAt == "2026-10-01T12:00:00.000Z")
    }

    @Test("notebook.get:success decodes a book-level note (null chapter) and a bookmark, with the page envelope")
    func getSuccessDecodes() throws {
        let response = try decode(NotebookResponse.self, Self.getSuccess)
        #expect(response.entries.count == 2)
        #expect(response.totalCount == 2)
        #expect(response.hasMore == false)
        #expect(response.nextCursor == nil)
        let bookLevel = response.entries[0]
        #expect(bookLevel.chapterNumber == nil)
        #expect(bookLevel.chapterTitle == nil)
        #expect(bookLevel.mutable == true)
        let bookmark = response.entries[1]
        #expect(bookmark.type == .bookmark)
        #expect(bookmark.quote == "The cue triggers the brain")
    }

    @Test("a later page carries its cursor; an envelope without paging keys leaves hasMore unknown, not false")
    func pagingKeys() throws {
        let page = try decode(
            NotebookResponse.self,
            #"{"entries":[],"items":[],"totalCount":750,"nextCursor":"eyJvIjo1MDB9","hasMore":true}"#
        )
        #expect(page.hasMore == true)
        #expect(page.nextCursor == "eyJvIjo1MDB9")
        #expect(page.totalCount == 750)
        let bare = try decode(NotebookResponse.self, #"{"entries":[]}"#)
        #expect(bare.hasMore == nil)
        #expect(bare.totalCount == nil)
    }

    @Test("the deployed highlight projection: snippet is the quote, updatedAt falls back, mutable absent is unknown")
    func deployedHighlightDecodes() throws {
        let entry = try decode(NotebookEntry.self, Self.deployedHighlight)
        #expect(entry.type == .highlight)
        #expect(entry.quote == "a quoted passage")
        #expect(entry.updatedAt == entry.createdAt)
        #expect(entry.mutable == nil)
    }

    @Test("a capture entry decodes as .capture with no book or chapter")
    func captureDecodes() throws {
        let entry = try decode(NotebookEntry.self, Self.captureEntry)
        #expect(entry.type == .capture)
        #expect(entry.chapterNumber == nil)
        #expect(entry.content == "A line worth keeping")
        #expect(entry.mutable == true)
    }

    @Test("a legacy entry's quote wins over snippet, and a cached entry round-trips mutable")
    func quotePrecedenceAndRoundTrip() throws {
        let legacy = try decode(
            NotebookEntry.self,
            #"{"entryId":"h1","bookId":"b","type":"highlight","quote":"q","snippet":"s","createdAt":"2026-01-01T00:00:00Z","mutable":false}"#
        )
        #expect(legacy.quote == "q")
        let cached = try JSONDecoder.chapterFlow.decode(NotebookEntry.self, from: JSONEncoder().encode(legacy))
        #expect(cached.mutable == false)
        #expect(cached.quote == "q")
    }
}
