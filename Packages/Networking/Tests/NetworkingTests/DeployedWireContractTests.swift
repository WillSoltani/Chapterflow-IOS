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

    @Test("notebook PATCH never encodes fields the deployed route cannot apply")
    func notebookPatchDropsUnsupportedFields() throws {
        // The deployed PATCH updates color / snippet / anchor only and rejects a
        // body with none of them. Note content/tags have no server-side update
        // route, so they are not part of the wire body and a caller owning a
        // durable write must check `hasServerApplicableFields` before sending.
        let noteEdit = NotebookUpdateRequest(content: "edited note", tags: ["a"])
        #expect(!noteEdit.hasServerApplicableFields)

        let endpoint = try Endpoints.patchNotebookEntry(entryId: "entry-1", body: noteEdit)
        let body = try bodyObject(endpoint)
        #expect(body["content"] == nil)
        #expect(body["tags"] == nil)
        #expect(Set(body.keys) == ["highlightId"])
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
        // `chapterId` and note `content` are producer context. The deployed
        // create route has no such fields, and no native producer supplies the
        // integer `chapterNumber` it requires yet — an OPEN, routed gap recorded
        // in contracts/native-ios/v1/contract-drift-ledger.json (notebook.post).
        let endpoint = try Endpoints.postNotebookEntry(
            NotebookEntryRequest(
                bookId: "book-1", chapterId: "ch-1", chapterNumber: nil,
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
        #expect(body["chapterNumber"] == nil)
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
