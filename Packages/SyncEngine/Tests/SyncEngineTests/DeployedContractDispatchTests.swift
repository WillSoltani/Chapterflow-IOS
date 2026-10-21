import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// WP-CONTRACT-03 — the offline outbox must replay against the DEPLOYED backend,
/// not the historical iOS guess.
///
/// Backend evidence:
/// - `app/app/api/book/me/reading-sessions/route.ts:52` — integer `deltaMs` in
///   1…3_600_000 is REQUIRED; the route has no session lifecycle;
/// - `route.ts:56-60` — `occurredAt` picks the reading-DAY bucket, so a row
///   drained the next morning must still carry the day it was read;
/// - `app/app/api/book/me/notebook/route.ts:220-253` — PATCH/DELETE live on the
///   collection path, keyed by `highlightId` in the body and `?id=` respectively;
/// - `app/app/api/book/_lib/notebook-highlights-core.ts:208-221` — PATCH applies
///   only `color` / `snippet` / `anchor`.
@Suite("Deployed-contract dispatch", .serialized)
struct DeployedContractDispatchTests {

    // MARK: - Reading sessions

    @Test("a queued reading session replays the measured increment and its reading day")
    @MainActor
    func readingSessionReplaysIncrement() async throws {
        let occurredAt = Date(timeIntervalSince1970: 1_700_000_000)
        let mutation = try PendingMutation.make(
            mutationId: "reading-session:a",
            userId: "account-a",
            kind: .readingSession,
            payload: ReadingSessionPayload(
                event: "heartbeat", bookId: "book-a", chapterId: "ch-a",
                sessionId: "local-session", deltaMs: 45_000, occurredAt: occurredAt
            )
        )
        let client = ContractRecordingClient(responseJSON: #"{"trackedMinutesToday":3}"#)
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .applied)
        let endpoint = try #require(await client.lastEndpoint)
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/reading-sessions")
        #expect(endpoint.idempotencyKey == "reading-session:a")
        let body = try requireBodyObject(endpoint)
        #expect(body["deltaMs"] as? Int == 45_000)
        #expect(body["occurredAt"] is String)
    }

    @Test("a legacy reading-session row without an increment is held, never replayed with invented time")
    @MainActor
    func legacyReadingSessionRowIsHeld() async throws {
        // A row written before the deltaMs contract. There is no truthful
        // duration to substitute, and the deployed validator rejects the body.
        let mutation = PendingMutation(
            mutationId: "reading-session:legacy",
            userId: "account-a",
            kindRaw: MutationKind.readingSession.rawValue,
            payloadJSON: #"{"event":"heartbeat","bookId":"book-a","chapterId":"ch-a"}"#
        )
        let client = ContractRecordingClient()
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .quarantined(.missingRequiredField))
        #expect(await client.callCount == 0)   // never sent for a certain 400
    }

    @Test("an increment outside the deployed range is quarantined, not retried forever")
    @MainActor
    func outOfRangeIncrementIsQuarantined() async throws {
        let mutation = try PendingMutation.make(
            mutationId: "reading-session:huge",
            userId: "account-a",
            kind: .readingSession,
            payload: ReadingSessionPayload(
                event: "end", bookId: "book-a", chapterId: "ch-a",
                sessionId: nil, deltaMs: ReadingSessionContract.maxDeltaMs + 1
            )
        )
        let client = ContractRecordingClient()
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .quarantined(.unrepresentableOnDeployedContract))
        #expect(await client.callCount == 0)
    }

    // MARK: - Listening sessions (WP-AUDIO-02)

    @Test("a queued listening session replays the AUDIO body, not the reading one")
    @MainActor
    func listeningSessionReplaysAudioBody() async throws {
        // The row exists because the increment was measured while the server
        // could not take it (offline, refused, or the app was about to die).
        // Replaying it has to reproduce the audio wire shape — chapter NUMBER and
        // `source: "audio"` — or the increment is credited under a correlation
        // context that never happened.
        let occurredAt = Date(timeIntervalSince1970: 1_700_000_000)
        let mutation = try PendingMutation.make(
            mutationId: "audio-session:book-a:2:player-a:1",
            userId: "account-a",
            kind: .listeningSession,
            payload: ListeningSessionPayload(
                event: "handoff", bookId: "book-a", chapterNumber: 2,
                sessionId: "player-a", deltaMs: 45_000, occurredAt: occurredAt
            )
        )
        let client = ContractRecordingClient(responseJSON: #"{"trackedMinutesToday":3}"#)
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .applied)
        let endpoint = try #require(await client.lastEndpoint)
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/reading-sessions")
        #expect(endpoint.idempotencyKey == "audio-session:book-a:2:player-a:1")
        let body = try requireBodyObject(endpoint)
        #expect(body["deltaMs"] as? Int == 45_000)
        #expect(body["chapterNumber"] as? Int == 2)
        #expect(body["source"] as? String == "audio")
        // The instant the interval ENDED travels with it, so a commute banked in
        // airplane mode is credited to the day it was listened to rather than to
        // the morning the drain finally ran (`route.ts:56-60`).
        #expect(body["occurredAt"] is String)
    }

    @Test("a listening row without a measured increment is held, never replayed with invented time")
    @MainActor
    func listeningRowWithoutIncrementIsHeld() async throws {
        let mutation = PendingMutation(
            mutationId: "audio-session:legacy",
            userId: "account-a",
            kindRaw: MutationKind.listeningSession.rawValue,
            payloadJSON: #"{"event":"handoff","bookId":"book-a","chapterNumber":2}"#
        )
        let client = ContractRecordingClient()
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .quarantined(.missingRequiredField))
        #expect(await client.callCount == 0)
    }

    @Test("a listening increment outside the deployed range is quarantined, not retried forever")
    @MainActor
    func outOfRangeListeningIncrementIsQuarantined() async throws {
        let mutation = try PendingMutation.make(
            mutationId: "audio-session:huge",
            userId: "account-a",
            kind: .listeningSession,
            payload: ListeningSessionPayload(
                event: "handoff", bookId: "book-a", chapterNumber: 1,
                sessionId: "player-a", deltaMs: 0
            )
        )
        let client = ContractRecordingClient()
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .quarantined(.unrepresentableOnDeployedContract))
        #expect(await client.callCount == 0)
    }

    @Test("a stuck listening increment cannot stall the same book's cursor")
    @MainActor
    func listeningRowsHaveTheirOwnCausalStream() throws {
        // Listening increments are additive and commutative: nothing about a
        // cursor patch depends on them. Sharing the `book:` stream would let one
        // increment the server keeps refusing block that book's progress writes
        // until the terminal retry ceiling.
        let listening = try PendingMutation.make(
            mutationId: "audio-session:stream", userId: "account-a", kind: .listeningSession,
            payload: ListeningSessionPayload(
                event: "handoff", bookId: "book-a", chapterNumber: 1,
                sessionId: "player-a", deltaMs: 1_000
            )
        )
        let cursor = try PendingMutation.make(
            mutationId: "cursor:stream", userId: "account-a", kind: .progressCursor,
            payload: ProgressCursorPayload(bookId: "book-a", chapterId: "ch-a")
        )
        let second = try PendingMutation.make(
            mutationId: "audio-session:stream-2", userId: "account-a", kind: .listeningSession,
            payload: ListeningSessionPayload(
                event: "handoff", bookId: "book-a", chapterNumber: 4,
                sessionId: "player-a", deltaMs: 1_000
            )
        )

        let listeningKey = SyncMutationSnapshot(from: listening).streamKey
        #expect(listeningKey != SyncMutationSnapshot(from: cursor).streamKey)
        // Two listening rows for one book still order among themselves.
        #expect(listeningKey == SyncMutationSnapshot(from: second).streamKey)
        // Account-scoped, like every other stream.
        #expect(listeningKey.hasPrefix("account-a|"))
    }

    // MARK: - Notebook

    @Test("a highlight update patches the collection route with the fields it can apply")
    @MainActor
    func highlightUpdatePatchesDeployedRoute() async throws {
        // Before WP-CONTRACT-03 this sent an EMPTY { content: nil, tags: nil }
        // body to /book/me/notebook/{entryId} — a route that does not exist, and
        // a body the real route rejects with 400 invalid_input.
        let mutation = try PendingMutation.make(
            mutationId: "highlight-update:a",
            userId: "account-a",
            kind: .highlightWrite,
            payload: HighlightWritePayload(
                entryId: "highlight:server-1",
                localAnnotationId: "local-1",
                bookId: "book-a",
                chapterId: "ch-a",
                variantKey: "core",
                toneKey: "plain",
                blockIndex: 3,
                blockType: "paragraph",
                startChar: 4,
                endChar: 21,
                snippet: "a quoted passage",
                color: "green"
            )
        )
        let client = ContractRecordingClient(
            responseJSON: #"{"entry":{"id":"highlight:server-1"}}"#
        )
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .applied)
        let endpoint = try #require(await client.lastEndpoint)
        #expect(endpoint.method == .patch)
        #expect(endpoint.path == "/book/me/notebook")
        let body = try requireBodyObject(endpoint)
        // The id keys on the BARE highlight id, not the namespaced entry id.
        #expect(body["highlightId"] as? String == "server-1")
        #expect(body["color"] as? String == "green")
        #expect(body["snippet"] as? String == "a quoted passage")
        let anchor = try #require(body["anchor"] as? [String: Any])
        #expect(anchor["variant"] as? String == "core")
        #expect(anchor["tone"] as? String == "plain")
    }

    @Test("a note text edit of a first-class note is PATCHed once and reported applied; a derived note is never sent")
    @MainActor
    func noteEditIsPatchedOnlyForFirstClassNotes() async throws {
        // W3-NOTEBOOK replaces "a note text edit is never sent and never
        // reported applied": the W1-BE-NOTEBOOK PATCH (BACKEND=e37a8b2,
        // notebook/route.ts PATCH, `parseNoteUpdateInput`) applies `content` /
        // `tags` to a `note:<uuid>` addressed by a body `id`. A derived note
        // (`note:<bookId>:<n>`) answers 409 entry_read_only, so it stays held.
        let firstClass = try PendingMutation.make(
            mutationId: "note-update:a",
            userId: "account-a",
            kind: .notebookWrite,
            payload: NotebookWritePayload(
                entryId: "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a",
                bookId: "book-a",
                chapterId: "ch-a",
                type: "note",
                content: "edited note"
            )
        )
        let client = ContractRecordingClient(
            responseJSON: #"{"entry":{"id":"note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a"}}"#
        )
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: firstClass))

        #expect(outcome == .applied)
        #expect(await client.callCount == 1)
        let endpoint = try #require(await client.lastEndpoint)
        #expect(endpoint.method == .patch)
        #expect(endpoint.path == "/book/me/notebook")
        #expect(endpoint.idempotencyKey == "note-update:a")
        let body = try requireBodyObject(endpoint)
        #expect(body["id"] as? String == "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a")
        #expect(body["content"] as? String == "edited note")
        #expect(body["highlightId"] == nil)

        let derived = try PendingMutation.make(
            mutationId: "note-update:derived",
            userId: "account-a",
            kind: .notebookWrite,
            payload: NotebookWritePayload(
                entryId: "note:book-a:3", bookId: "book-a", chapterId: "ch-a",
                type: "note", content: "edited note"
            )
        )
        let derivedClient = ContractRecordingClient()
        let derivedEngine = SyncEngine(apiClient: derivedClient, container: deployedContractContainer)
        let derivedOutcome = try await derivedEngine.dispatchMutation(SyncMutationSnapshot(from: derived))
        #expect(derivedOutcome == .quarantined(.unrepresentableOnDeployedContract))
        #expect(await derivedClient.callCount == 0)
    }

    @Test("a highlight create with no chapterNumber is refused before transport")
    @MainActor
    func highlightCreateWithoutChapterNumberIsHeld() async throws {
        // notebook-highlights-core.ts requireChapterNumber 400s on an absent
        // value, and HighlightWritePayload carries only the opaque string
        // chapterId. The request must never reach the wire.
        let mutation = try PendingMutation.make(
            mutationId: "highlight-create:a",
            userId: "account-a",
            kind: .highlightWrite,
            payload: HighlightWritePayload(
                entryId: nil,
                localAnnotationId: nil,
                bookId: "book-a",
                chapterId: "ch-a",
                variantKey: "core",
                toneKey: "plain",
                blockIndex: 1,
                blockType: "paragraph",
                startChar: 0,
                endChar: 9,
                snippet: "a passage",
                color: "yellow"
            )
        )
        let client = ContractRecordingClient()
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .quarantined(.unrepresentableOnDeployedContract))
        #expect(await client.callCount == 0)   // no round trip on a certain 400
    }

    @Test("a note or bookmark create carrying its chapterNumber is POSTed with the W1 body")
    @MainActor
    func noteAndBookmarkCreatesAreSent() async throws {
        // W3-NOTEBOOK replaces "a note or bookmark create is refused before
        // transport": the W1-BE-NOTEBOOK POST (BACKEND=e37a8b2,
        // `parseNoteCreateInput` / `parseBookmarkCreateInput`) creates both.
        // The rows are stored JSON as the producer journals them.
        for type in ["note", "bookmark"] {
            let mutation = PendingMutation(
                mutationId: "notebook-create:\(type)",
                userId: "account-a",
                kindRaw: MutationKind.notebookWrite.rawValue,
                payloadJSON: #"{"bookId":"book-a","chapterId":"ch-a","chapterNumber":2,"type":"\#(type)","content":"text","quote":"x"}"#
            )
            let client = ContractRecordingClient(
                responseJSON: #"{"entry":{"id":"\#(type):9e8d7c6b-5a49-4382-b1a0-f9e8d7c6b5a4"}}"#
            )
            let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

            let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

            #expect(outcome == .applied)
            #expect(await client.callCount == 1)
            let endpoint = try #require(await client.lastEndpoint)
            #expect(endpoint.method == .post)
            #expect(endpoint.idempotencyKey == "notebook-create:\(type)")
            let body = try requireBodyObject(endpoint)
            #expect(body["type"] as? String == type)
            #expect(body["chapterNumber"] as? Int == 2)
            #expect(body["snippet"] as? String == "x")
            #expect(body["chapterId"] == nil)
            // A bookmark has no text of its own on the W1 contract.
            #expect((body["content"] as? String) == (type == "note" ? "text" : nil))
        }
    }

    @Test("a highlight delete targets the deployed collection route with the bare id")
    @MainActor
    func highlightDeleteTargetsDeployedRoute() throws {
        let endpoint = Endpoints.deleteNotebookEntry(entryId: "highlight:server-1")
        #expect(endpoint.method == .delete)
        #expect(endpoint.path == "/book/me/notebook")
        #expect(endpoint.query == [URLQueryItem(name: "id", value: "server-1")])
    }
}

// MARK: - Test doubles & helpers

private func requireBodyObject(_ endpoint: Endpoint) throws -> [String: Any] {
    let data = try #require(endpoint.httpBody)
    let object = try JSONSerialization.jsonObject(with: data)
    return try #require(object as? [String: Any])
}

private actor ContractRecordingClient: APIClientProtocol {
    private(set) var callCount = 0
    private(set) var lastEndpoint: Endpoint?
    private let responseJSON: String

    init(responseJSON: String = "{}") {
        self.responseJSON = responseJSON
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        callCount += 1
        lastEndpoint = endpoint
        return try JSONDecoder().decode(T.self, from: Data(responseJSON.utf8))
    }
}

// swiftlint:disable:next force_try
private let deployedContractContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV7.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()
