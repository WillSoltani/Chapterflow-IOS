import Foundation
import Testing
@testable import Networking

// WP-CONTRACT-03 — the native wire must match the DEPLOYED backend contract at
// the pinned revision ef6f6a7ee, not the historical iOS-side guess.
//
// Backend evidence for every expectation in this file:
//  - app/app/api/book/me/reading-sessions/route.ts:52-55  — requireInteger(body.deltaMs, "deltaMs", { min: 1, max: 60 * 60 * 1000 })
//  - app/app/api/book/me/reading-sessions/route.ts:135-138 — success body is { readingDay, trackedMinutesToday }; NO sessionId
//  - app/app/api/book/me/notebook/route.ts:239-253        — DELETE reads the id from ?id= / ?highlightId= on /book/me/notebook
//  - app/app/api/book/me/notebook/route.ts:220-236        — PATCH reads highlightId from the BODY on /book/me/notebook
//  - app/app/api/book/me/notebook/route.ts:216            — POST responds { entry: NotebookEntry } with HTTP 201
//  - app/app/api/book/_lib/notebook-highlights-core.ts:186-194 — create requires bookId, integer chapterNumber, color, top-level snippet, anchor
//  - app/app/api/book/_lib/notebook-highlights-core.ts:110-127 — anchor keys are variant/tone/blockType/blockIndex/startChar/endChar
//  - app/app/api/book/_lib/notebook-highlights-core.ts:224-240 — entry.id is namespaced "highlight:<uuid>"

private func bodyObject(_ endpoint: Endpoint) throws -> [String: Any] {
    let data = try #require(endpoint.httpBody)
    let object = try JSONSerialization.jsonObject(with: data)
    return try #require(object as? [String: Any])
}

@Suite("Deployed wire contract (ef6f6a7ee)")
struct DeployedWireContractTests {

    // MARK: - Reading sessions

    @Test("reading-session POST carries an in-range integer deltaMs")
    func readingSessionSendsDeltaMs() throws {
        let endpoint = try Endpoints.postReadingSessionEvent(
            event: "heartbeat",
            bookId: "book-1",
            chapterId: "ch-1",
            sessionId: "local-session",
            increment: ReadingSessionIncrement(
                deltaMs: 30_000,
                occurredAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        )
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/reading-sessions")

        let body = try bodyObject(endpoint)
        // The deployed validator rejects the request with 400 invalid_input when
        // deltaMs is absent, non-integer, or outside 1…3_600_000.
        let deltaMs = try #require(body["deltaMs"] as? Int)
        #expect(deltaMs == 30_000)
        #expect(deltaMs >= ReadingSessionContract.minDeltaMs)
        #expect(deltaMs <= ReadingSessionContract.maxDeltaMs)
        #expect(body["bookId"] as? String == "book-1")
        // occurredAt decides the server-side reading DAY bucket; a replayed
        // offline post must not land on the drain day.
        #expect(body["occurredAt"] is String)
    }

    @Test("reading-session POST refuses a delta the deployed validator would reject")
    func readingSessionRejectsOutOfRangeDelta() {
        #expect(throws: ReadingSessionContractError.self) {
            _ = try Endpoints.postReadingSessionEvent(
                event: "heartbeat", bookId: "b", chapterId: "c",
                sessionId: nil, increment: ReadingSessionIncrement(deltaMs: 0)
            )
        }
        #expect(throws: ReadingSessionContractError.self) {
            _ = try Endpoints.postReadingSessionEvent(
                event: "heartbeat", bookId: "b", chapterId: "c",
                sessionId: nil,
                increment: ReadingSessionIncrement(deltaMs: ReadingSessionContract.maxDeltaMs + 1)
            )
        }
    }

    @Test("reading-session response decodes the deployed { readingDay, trackedMinutesToday } body")
    func readingSessionResponseDecodes() throws {
        let data = Data(#"{"readingDay":{"totalActiveMs":120000},"trackedMinutesToday":2}"#.utf8)
        let decoded = try JSONCoding.decoder.decode(ReadingSessionAcceptedResponse.self, from: data)
        #expect(decoded.trackedMinutesToday == 2)
        #expect(decoded.readingDay?.totalActiveMs == 120_000)
    }

    @Test("reading-session response with history off carries a zero total, not an absent one")
    func readingSessionResponseCarriesZeroWhenHistoryIsOff() throws {
        // The route initialises `readingDay = { totalActiveMs: 0 }`
        // (`route.ts:73`), overwrites it only when Save Reading History is on
        // (`route.ts:75-82`), and always returns it with
        // `trackedMinutesToday` (`route.ts:144-146`). So the history-off body
        // is a ZERO, not an omission — decoding it must not throw, and the
        // zero must stay distinguishable from "the client measured nothing".
        let data = Data(#"{"readingDay":{"totalActiveMs":0},"trackedMinutesToday":0}"#.utf8)
        let decoded = try JSONCoding.decoder.decode(ReadingSessionAcceptedResponse.self, from: data)
        #expect(decoded.readingDay?.totalActiveMs == 0)
        #expect(decoded.trackedMinutesToday == 0)
        // Present-and-zero, which is what the route sends; an absent key would
        // decode to nil and mean something else entirely.
        #expect(decoded.readingDay != nil)
    }

    // MARK: - Audio sessions

    @Test("audio-session POST carries deltaMs derived from the incremental listening seconds")
    func audioSessionSendsDeltaMs() throws {
        let endpoint = try Endpoints.postAudioSessionEvent(
            event: "heartbeat",
            bookId: "book-1",
            chapterNumber: 3,
            sessionId: "local-session",
            listeningSeconds: 30.4
        )
        let body = try bodyObject(endpoint)
        #expect(body["deltaMs"] as? Int == 30_400)
        #expect(body["source"] as? String == "audio")
    }

    @Test("audio-session POST refuses a zero/absent listening increment")
    func audioSessionRejectsZeroIncrement() {
        #expect(throws: ReadingSessionContractError.self) {
            _ = try Endpoints.postAudioSessionEvent(
                event: "start", bookId: "b", chapterNumber: 1,
                sessionId: nil, listeningSeconds: nil
            )
        }
        #expect(throws: ReadingSessionContractError.self) {
            _ = try Endpoints.postAudioSessionEvent(
                event: "end", bookId: "b", chapterNumber: 1,
                sessionId: nil, listeningSeconds: 0
            )
        }
    }

    // MARK: - Notebook delete

    @Test("notebook DELETE targets /book/me/notebook with the id in the query")
    func notebookDeleteTargetsDeployedRoute() {
        let endpoint = Endpoints.deleteNotebookEntry(entryId: "abc-123")
        #expect(endpoint.method == .delete)
        #expect(endpoint.path == "/book/me/notebook")
        #expect(endpoint.query == [URLQueryItem(name: "id", value: "abc-123")])
    }

    @Test("notebook DELETE strips the namespaced entry-id prefix the GET returns")
    func notebookDeleteNormalisesEntryId() {
        // GET /me/notebook projects highlights as id = "highlight:<uuid>", but
        // deleteHighlight keys on the BARE highlightId.
        let endpoint = Endpoints.deleteNotebookEntry(entryId: "highlight:abc-123")
        #expect(endpoint.query == [URLQueryItem(name: "id", value: "abc-123")])
    }

    // MARK: - Notebook patch

    @Test("notebook PATCH targets /book/me/notebook with highlightId in the body")
    func notebookPatchTargetsDeployedRoute() throws {
        let endpoint = try Endpoints.patchNotebookEntry(
            entryId: "highlight:abc-123",
            body: NotebookUpdateRequest(color: "green")
        )
        #expect(endpoint.method == .patch)
        #expect(endpoint.path == "/book/me/notebook")
        let body = try bodyObject(endpoint)
        #expect(body["highlightId"] as? String == "abc-123")
        #expect(body["color"] as? String == "green")
    }

    // W3-NOTEBOOK replaces "notebook PATCH never encodes fields the deployed
    // route cannot apply" and "notebook PATCH refuses a body the deployed route
    // would reject with 400". At BACKEND=e37a8b2 (W1-BE-NOTEBOOK) the PATCH
    // classifies the body `id` (`notebook-entries-core.ts` `classifyNotebookEntryId`,
    // 410-438): a `note:<uuid>` takes `content` / `tags` (`parseNoteUpdateInput`,
    // 349-361); a bare or `highlight:` id keeps the highlight body; bookmark and
    // capture ids answer 400 unsupported_update and derived ids 409 entry_read_only.

    @Test("notebook PATCH of a note:<uuid> sends exactly { id, content, tags }; a highlight id keeps the legacy body")
    func notebookPatchEncodesFirstClassNoteEdit() throws {
        let note = try Endpoints.patchNotebookEntry(
            entryId: "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a",
            body: NotebookUpdateRequest(content: "Make the cue obvious and easy.", tags: [], color: "blue")
        )
        #expect(note.method == .patch)
        #expect(note.path == "/book/me/notebook")
        let body = try bodyObject(note)
        #expect(Set(body.keys) == ["id", "content", "tags"])
        #expect(body["id"] as? String == "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a")
        #expect(body["content"] as? String == "Make the cue obvious and easy.")
        #expect(body["tags"] as? [String] == [])

        let highlight = try Endpoints.patchNotebookEntry(
            entryId: "entry-1",
            body: NotebookUpdateRequest(content: "edited note", tags: ["a"], color: "blue")
        )
        #expect(Set(try bodyObject(highlight).keys) == ["highlightId", "color"])
    }

    @Test("notebook PATCH refuses a note edit the addressed entry cannot take")
    func notebookPatchRefusesUnaddressableEdits() {
        let noteEdit = NotebookUpdateRequest(content: "edited note", tags: ["a"])
        for entryId in [
            "entry-1",                                                   // a highlight: no text to edit
            "highlight:abc-123",
            "note:atomic-habits:3",                                      // derived: 409 entry_read_only
            "bookmark:9e8d7c6b-5a49-4382-b1a0-f9e8d7c6b5a4",             // 400 unsupported_update
            "capture:3f2504e0-4f89-41d3-9a0c-0305e82c3301",
        ] {
            #expect(throws: NotebookContractError.unsupportedUpdateFields) {
                _ = try Endpoints.patchNotebookEntry(entryId: entryId, body: noteEdit)
            }
        }
        #expect(throws: NotebookContractError.unsupportedUpdateFields) {
            _ = try Endpoints.patchNotebookEntry(
                entryId: "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a",
                body: NotebookUpdateRequest(color: "blue")
            )
        }
    }

    // MARK: - Notebook create

    @Test("notebook POST body uses the deployed create field names")
    func notebookCreateUsesDeployedFieldNames() throws {
        let request = NotebookEntryRequest(
            bookId: "book-1",
            chapterId: "ch-1",
            chapterNumber: 4,
            type: "highlight",
            snippet: "a quoted passage",
            color: "yellow",
            anchor: NotebookEntryRequest.Anchor(
                variantKey: "core",
                toneKey: "plain",
                blockIndex: 2,
                blockType: "paragraph",
                startChar: 5,
                endChar: 20,
                snippet: "a quoted passage"
            )
        )
        let endpoint = try Endpoints.postNotebookEntry(request)
        #expect(endpoint.path == "/book/me/notebook")
        let body = try bodyObject(endpoint)
        #expect(body["chapterNumber"] as? Int == 4)
        #expect(body["snippet"] as? String == "a quoted passage")
        #expect(body["color"] as? String == "yellow")
        #expect(body["type"] as? String == "highlight")
        let anchor = try #require(body["anchor"] as? [String: Any])
        #expect(anchor["variant"] as? String == "core")
        #expect(anchor["tone"] as? String == "plain")
        #expect(anchor["blockType"] as? String == "paragraph")
        #expect(anchor["blockIndex"] as? Int == 2)
        #expect(anchor["startChar"] as? Int == 5)
        #expect(anchor["endChar"] as? Int == 20)
        // The deployed anchor validator keeps ONLY the six known keys.
        #expect(anchor["snippet"] == nil)
        #expect(anchor["variantKey"] == nil)
    }

    @Test("notebook POST never sends the native chapterId the route has no field for")
    func notebookCreateOmitsNativeOnlyFields() throws {
        // `chapterId` and note `content` are producer context; the deployed
        // create route has no such fields and would ignore them.
        let endpoint = try Endpoints.postNotebookEntry(
            NotebookEntryRequest(
                bookId: "book-1", chapterId: "ch-1", chapterNumber: 7,
                type: "highlight", content: "n/a", snippet: "x", color: "yellow",
                anchor: NotebookEntryRequest.Anchor(
                    variantKey: "core", toneKey: "plain", blockIndex: 0,
                    blockType: "paragraph", startChar: 0, endChar: 1, snippet: "x"
                )
            )
        )
        let body = try bodyObject(endpoint)
        #expect(body["chapterId"] == nil)
        #expect(body["content"] == nil)
        #expect(body["quote"] == nil)
        #expect(body["chapterNumber"] as? Int == 7)
    }

    @Test("notebook POST refuses a create without the integer chapterNumber the route requires")
    func notebookCreateRefusesMissingChapterNumber() {
        // requireChapterNumber rejects an absent value with 400 invalid_input
        // (notebook-highlights-core.ts:156-161,186-194). No native producer
        // supplies it yet — an OPEN, routed gap recorded in
        // contracts/native-ios/v1/contract-drift-ledger.json (notebook.post) —
        // so the request must never leave the device.
        #expect(throws: NotebookContractError.missingChapterNumber) {
            _ = try Endpoints.postNotebookEntry(
                NotebookEntryRequest(
                    bookId: "book-1", chapterId: "ch-1", chapterNumber: nil,
                    type: "highlight", snippet: "x", color: "yellow"
                )
            )
        }
    }

    // W3-NOTEBOOK replaces "notebook POST refuses a note or bookmark the create
    // route cannot serve". At BACKEND=e37a8b2 the POST dispatches on `type`
    // (`notebook-entries-core.ts` `parseNotebookCreateInput`, 324-344): note
    // (219-240), bookmark (242-258) and capture (265-322). The registry request
    // fixture `notebook.post` (native-contract-registry.ts:618-636) is the note.

    @Test("notebook POST encodes note, bookmark and capture bodies with exactly the W1 keys")
    func notebookCreateEncodesFirstClassBodies() throws {
        let anchor = NotebookEntryRequest.Anchor(
            variantKey: "standard", toneKey: "direct", blockIndex: 2,
            blockType: "paragraph", startChar: 10, endChar: 42, snippet: "The cue triggers the brain"
        )
        let note = try bodyObject(Endpoints.postNotebookEntry(NotebookEntryRequest(
            bookId: "atomic-habits", chapterId: "ch-3", chapterNumber: 3, type: "note",
            content: "Make the cue obvious.", snippet: "The cue triggers the brain",
            color: "yellow", anchor: anchor, tags: ["ai-answer"]
        )))
        #expect(Set(note.keys) == ["type", "bookId", "chapterNumber", "content", "tags", "snippet", "color", "anchor"])
        #expect(note["type"] as? String == "note")
        #expect(note["chapterNumber"] as? Int == 3)
        #expect(note["content"] as? String == "Make the cue obvious.")
        #expect(note["tags"] as? [String] == ["ai-answer"])

        let bookLevel = try bodyObject(Endpoints.postNotebookEntry(NotebookEntryRequest(
            bookId: "atomic-habits", chapterId: "", type: "note",
            content: "Q: …\n\nA: …", tags: ["ai-answer"], isBookLevel: true
        )))
        #expect(Set(bookLevel.keys) == ["type", "bookId", "chapterNumber", "content", "tags"])
        #expect(bookLevel["chapterNumber"] is NSNull)

        let bookmark = try bodyObject(Endpoints.postNotebookEntry(NotebookEntryRequest(
            bookId: "atomic-habits", chapterId: "ch-3", chapterNumber: 3, type: "bookmark",
            content: "ignored", snippet: "The cue triggers the brain", anchor: anchor
        )))
        #expect(Set(bookmark.keys) == ["type", "bookId", "chapterNumber", "snippet", "anchor"])

        let capture = try bodyObject(Endpoints.postNotebookEntry(.capture(.init(
            captureId: "3f2504e0-4f89-41d3-9a0c-0305e82c3301", kind: "link",
            content: "https://example.com/a", userNote: "read later",
            sourceTitle: "An article", sourceURL: "https://example.com/a",
            capturedAt: Date(timeIntervalSince1970: 1_790_855_880)
        ))))
        #expect(Set(capture.keys) == [
            "type", "captureId", "kind", "content", "userNote", "sourceTitle", "sourceURL",
            "capturedAt", "bookId", "chapterNumber",
        ])
        #expect(capture["type"] as? String == "capture")
        #expect(capture["capturedAt"] as? String == "2026-10-01T11:58:00.000Z")
        #expect(capture["bookId"] is NSNull)
        #expect(capture["chapterNumber"] is NSNull)
    }

    @Test("notebook POST refuses a bookmark or a non-book-level note without its chapterNumber, and unknown types")
    func notebookCreateRefusesChapterlessAndUnknown() {
        for type in ["note", "bookmark"] {
            #expect(throws: NotebookContractError.missingChapterNumber) {
                _ = try Endpoints.postNotebookEntry(NotebookEntryRequest(
                    bookId: "b", chapterId: "ch-1", type: type, content: "text"
                ))
            }
        }
        #expect(throws: NotebookContractError.missingChapterNumber) {
            _ = try Endpoints.postNotebookEntry(NotebookEntryRequest(
                bookId: "b", chapterId: "", type: "bookmark", isBookLevel: true
            ))
        }
        #expect(throws: NotebookContractError.unsupportedEntryType("commitment")) {
            _ = try Endpoints.postNotebookEntry(NotebookEntryRequest(
                bookId: "b", chapterId: "ch-1", chapterNumber: 1, type: "commitment", content: "x"
            ))
        }
    }

    @Test("notebook POST response decodes the deployed { entry } envelope and bare id")
    func notebookCreateResponseDecodes() throws {
        let data = Data(#"{"entry":{"id":"highlight:abc-123","type":"highlight","bookId":"b","chapterNumber":1,"content":"x","createdAt":"2026-01-01T00:00:00.000Z"}}"#.utf8)
        let decoded = try JSONCoding.decoder.decode(NotebookCreateResponse.self, from: data)
        #expect(decoded.entry.id == "highlight:abc-123")
        // The id used for a later DELETE/PATCH is the bare highlight id.
        #expect(decoded.highlightId == "abc-123")
    }
}
