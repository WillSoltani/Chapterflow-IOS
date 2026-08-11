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

    @Test("a note text edit is never sent and never reported applied")
    @MainActor
    func noteEditIsNotSentOrApplied() async throws {
        // No deployed route updates a note's content or tags, so the durable row
        // must be held — not transported, and not marked applied.
        let mutation = try PendingMutation.make(
            mutationId: "note-update:a",
            userId: "account-a",
            kind: .notebookWrite,
            payload: NotebookWritePayload(
                entryId: "entry-1",
                localAnnotationId: "local-1",
                bookId: "book-a",
                chapterId: "ch-a",
                type: "note",
                content: "edited note"
            )
        )
        let client = ContractRecordingClient()
        let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        // Permanent, not transient: held and counted rather than retried to the
        // terminal ceiling against a route that can never accept it.
        #expect(outcome == .quarantined(.unrepresentableOnDeployedContract))
        #expect(await client.callCount == 0)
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

    @Test("a note or bookmark create is refused before transport")
    @MainActor
    func noteCreateIsNotSent() async throws {
        // POST /book/me/notebook creates highlights only (400 unsupported_type
        // otherwise), so these rows are held for the create route they need.
        for type in ["note", "bookmark"] {
            let mutation = try PendingMutation.make(
                mutationId: "notebook-create:\(type)",
                userId: "account-a",
                kind: .notebookWrite,
                payload: NotebookWritePayload(
                    entryId: nil,
                    localAnnotationId: nil,
                    bookId: "book-a",
                    chapterId: "ch-a",
                    type: type,
                    content: "text"
                )
            )
            let client = ContractRecordingClient()
            let engine = SyncEngine(apiClient: client, container: deployedContractContainer)

            let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

            #expect(outcome == .quarantined(.unrepresentableOnDeployedContract))
            #expect(await client.callCount == 0)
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
    return try ModelContainer(for: schema, configurations: configuration)
}()
