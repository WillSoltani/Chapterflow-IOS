import Foundation
import Testing
@testable import Networking

/// W3-NOTEBOOK — entry identity and paging on the W1-BE-NOTEBOOK notebook route
/// (BACKEND=e37a8b2602c38dc461b45952c39a3bb71e2e9e05).
///
/// - `notebook-entries-core.ts` `classifyNotebookEntryId` (410-438): a bare id or
///   `highlight:<id>` is a highlight; `note|bookmark|capture:<uuid>` (no further
///   `:`) is a first-class row; `note:<book>:<n>` / `bookmark:<book>:<n>:<i>` /
///   `commitment:*` are derived and read-only.
/// - `notebook/route.ts` GET: `parseListPaginationParams(url, { defaultLimit: 500 })`
///   reads `?cursor=` and answers `{ entries, items, totalCount, nextCursor, hasMore }`.
@Suite("Notebook wire identity")
struct NotebookWireIdentityTests {

    @Test("bareHighlightId strips only the highlight: namespace; first-class and derived ids go verbatim")
    func bareHighlightIdStaysNarrow() {
        #expect(NotebookEntryID.bareHighlightId("highlight:abc-123") == "abc-123")
        for verbatim in [
            "abc-123",
            "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a",
            "bookmark:9e8d7c6b-5a49-4382-b1a0-f9e8d7c6b5a4",
            "capture:3f2504e0-4f89-41d3-9a0c-0305e82c3301",
            "note:atomic-habits:3",
            "bookmark:atomic-habits:3:0",
        ] {
            #expect(NotebookEntryID.bareHighlightId(verbatim) == verbatim)
            #expect(
                Endpoints.deleteNotebookEntry(entryId: verbatim).query
                    == [URLQueryItem(name: "id", value: verbatim)]
            )
        }
    }

    @Test("first-class ids have exactly one colon; derived ids are not first-class")
    func firstClassClassification() {
        #expect(NotebookEntryID.isFirstClassNote("note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a"))
        #expect(!NotebookEntryID.isFirstClassNote("note:atomic-habits:3"))
        #expect(!NotebookEntryID.isFirstClassNote("note:"))
        #expect(!NotebookEntryID.isFirstClassNote("bookmark:9e8d7c6b-5a49-4382-b1a0-f9e8d7c6b5a4"))
        #expect(!NotebookEntryID.isFirstClassNote("highlight:abc"))
    }

    @Test("the create response's stored id keeps a first-class namespace and strips a highlight's")
    func createResponseStoredId() throws {
        let note = try JSONCoding.decoder.decode(
            NotebookCreateResponse.self,
            from: Data(#"{"entry":{"id":"note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a","type":"note","mutable":true}}"#.utf8)
        )
        #expect(note.storedEntryId == "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a")
        let highlight = try JSONCoding.decoder.decode(
            NotebookCreateResponse.self,
            from: Data(#"{"entry":{"id":"highlight:abc-123"}}"#.utf8)
        )
        #expect(highlight.storedEntryId == "abc-123")
    }

    @Test("getNotebook sends the cursor it is given, and none on the first page")
    func getNotebookCarriesCursor() {
        #expect(Endpoints.getNotebook().query.isEmpty)
        let next = Endpoints.getNotebook(cursor: "eyJvZmZzZXQiOjUwMH0")
        #expect(next.method == .get)
        #expect(next.path == "/book/me/notebook")
        #expect(next.query == [URLQueryItem(name: "cursor", value: "eyJvZmZzZXQiOjUwMH0")])
        let filtered = Endpoints.getNotebook(bookId: "b", chapter: 2, cursor: "c")
        #expect(Set(filtered.query) == [
            URLQueryItem(name: "bookId", value: "b"),
            URLQueryItem(name: "chapter", value: "2"),
            URLQueryItem(name: "cursor", value: "c"),
        ])
    }
}
