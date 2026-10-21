import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// WP-READTIME-01 — what the drain does with notebook mutations, pinned against
/// the route the backend actually deploys.
///
/// This suite replaces WP-NOTE-02's `NotebookEntryRouteFailClosedTests`, which
/// refused **every** entry-scoped notebook write on the premise that no such
/// route existed. It does exist: `app/app/api/book/me/notebook/route.ts` @
/// `ef6f6a7ee` exports GET/POST/PATCH/DELETE on the COLLECTION path —
/// - 192-218 `POST`   → `{ entry }`, 201
/// - 220-237 `PATCH`  → `highlightId` in the BODY
/// - 239-253 `DELETE` → id in the QUERY (`?id=` / `?highlightId=`)
///
/// So the refusal is no longer about the route existing; it is about what the
/// route can represent. All three mutations address the HIGHLIGHT table only
/// (`notebook-highlight-repo.ts`), and PATCH applies just `color` / `snippet` /
/// `anchor` (`notebook-highlights-core.ts:208-221`). Every assertion the old
/// suite made has a counterpart here, stating the correct outcome:
///
/// | Old claim | Now |
/// |---|---|
/// | a queued delete is never sent | it IS sent, to the collection route, with the bare id |
/// | a refused delete restores the entry | a CONFIRMED delete removes it; a FAILED one keeps it |
/// | a note update is never sent | a `note:<uuid>` edit IS sent as `{ id, content, tags }` (W1-BE-NOTEBOOK); any other id with only note fields is not |
/// | a highlight update is never sent | it IS sent, carrying colour / snippet / anchor |
/// | a note create is dispatched | it IS dispatched with its chapterNumber (W1-BE-NOTEBOOK); without one it is held |
/// | entry routes dispatch when available | they dispatch, full stop |
///
/// A write that reaches the wire is not "held": the row is applied and cleared.
/// A write the contract cannot express is held, counted, and left recoverable —
/// never deleted, never reported applied.
@Suite("Notebook collection-route dispatch", .serialized)
struct NotebookCollectionRouteDispatchTests {

    @Test("a queued delete is sent to the deployed collection route and clears its row")
    @MainActor
    func deployedDeleteIsSentAndApplied() async throws {
        let context = try resetCollectionJournal()
        insertPendingDelete(in: context)
        try context.save()
        let client = CollectionRecordingClient(responseJSON: "{\"deleted\":true}")
        let engine = SyncEngine(apiClient: client, container: collectionRouteContainer)

        await engine.drainAndWait(userId: "account-a")

        let verification = ModelContext(collectionRouteContainer)
        #expect(await client.callCount == 1)
        #expect(await client.paths == ["/book/me/notebook"])
        // The id travels in the query, and BARE: `notebook-highlight-repo` keys on
        // the stored `highlightId`, not the namespaced `highlight:<uuid>` the GET
        // projects.
        #expect(await client.queries.first == [URLQueryItem(name: "id", value: "entry-fail-closed")])
        #expect(await client.methods == [.delete])
        // Confirmed by the server, so the local tombstone and the journal row go.
        #expect(fetchCollectionAnnotation("fail-closed-delete", from: verification) == nil)
        #expect(fetchCollectionMutation(
            "annotation-delete:fail-closed-delete",
            from: verification
        ) == nil)
    }

    @Test("a delete the server refuses keeps the entry recoverable instead of losing it")
    @MainActor
    func refusedDeleteKeepsTheEntryRecoverable() async throws {
        // The replacement for "a refused delete restores the entry": the request
        // is now made, so the honest failure mode is a server that says no. An
        // unconfirmed delete is UNKNOWN, never done — the hidden row and the
        // journal row both survive, so nothing the user still owns is lost.
        let context = try resetCollectionJournal()
        insertPendingDelete(in: context)
        try context.save()
        let client = CollectionRecordingClient(
            stubbedError: .server(code: "internal", message: "boom", requestId: nil)
        )
        let engine = SyncEngine(apiClient: client, container: collectionRouteContainer)

        await engine.drainAndWait(userId: "account-a")

        let verification = ModelContext(collectionRouteContainer)
        #expect(await client.callCount >= 1)
        let mutation = try #require(fetchCollectionMutation(
            "annotation-delete:fail-closed-delete",
            from: verification
        ))
        // A transport failure is RETRYABLE, not terminal: `.failed` keeps the row
        // in later drains, where `.quarantined` would take it out of them.
        #expect(mutation.status == .failed)
        #expect(mutation.payloadJSON.contains("entry-fail-closed"))
        let annotation = try #require(fetchCollectionAnnotation(
            "fail-closed-delete",
            from: verification
        ))
        #expect(annotation.syncStatus == .pendingDelete)
        #expect(annotation.serverEntryId == "entry-fail-closed")
        #expect(annotation.content == "private note")
    }

    @Test("a queued note text edit of note:<uuid> is sent as { id, content }; the same edit on a non-note id is never sent")
    @MainActor
    func noteUpdateIsSentOnlyToFirstClassNotes() async throws {
        // W3-NOTEBOOK replaces "a queued note text edit is never sent, and never
        // reported applied". The W1-BE-NOTEBOOK PATCH (BACKEND=e37a8b2,
        // notebook/route.ts PATCH, `classifyNotebookEntryId` +
        // `parseNoteUpdateInput`) edits a first-class note addressed by body
        // `id`. A bare id still means a highlight, which has no text to edit, so
        // that row is held exactly as before.
        _ = try resetCollectionJournal()
        let client = CollectionRecordingClient(
            responseJSON: "{\"entry\":{\"id\":\"note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a\"}}"
        )
        let engine = SyncEngine(apiClient: client, container: collectionRouteContainer)
        let firstClass = try PendingMutation.make(
            userId: "account-a",
            kind: .notebookWrite,
            payload: NotebookWritePayload(
                entryId: "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a",
                bookId: "book-a",
                chapterId: "chapter-a",
                type: "note",
                content: "edited text"
            )
        )
        let highlightAddressed = try PendingMutation.make(
            userId: "account-a",
            kind: .notebookWrite,
            payload: NotebookWritePayload(
                entryId: "entry-fail-closed",
                bookId: "book-a",
                chapterId: "chapter-a",
                type: "note",
                content: "edited text"
            )
        )

        let sent = try await engine.dispatchMutation(SyncMutationSnapshot(from: firstClass))
        let held = try await engine.dispatchMutation(SyncMutationSnapshot(from: highlightAddressed))

        #expect(sent == .applied)
        #expect(held == .quarantined(.unrepresentableOnDeployedContract))
        #expect(await client.methods == [.patch])
        #expect(await client.paths == ["/book/me/notebook"])
        let body = try #require(await client.bodies.first)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["id"] as? String == "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a")
        #expect(object["content"] as? String == "edited text")
    }

    @Test("a queued highlight update reaches the deployed route with the fields it applies")
    @MainActor
    func highlightUpdateIsSent() async throws {
        // The inversion: this write used to be refused outright. It is a real
        // recolour, and the route takes it.
        _ = try resetCollectionJournal()
        let client = CollectionRecordingClient(
            responseJSON: "{\"entry\":{\"id\":\"highlight:entry-fail-closed\"}}"
        )
        let engine = SyncEngine(apiClient: client, container: collectionRouteContainer)
        let mutation = try PendingMutation.make(
            userId: "account-a",
            kind: .highlightWrite,
            payload: HighlightWritePayload(
                entryId: "highlight:entry-fail-closed",
                bookId: "book-a",
                chapterId: "chapter-a",
                variantKey: "medium",
                toneKey: "direct",
                blockIndex: 0,
                blockType: "paragraph",
                startChar: 0,
                endChar: 4,
                snippet: "text",
                color: "yellow"
            )
        )

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .applied)
        #expect(await client.methods == [.patch])
        #expect(await client.paths == ["/book/me/notebook"])
        let body = try #require(await client.bodies.first)
        let object = try #require(
            try JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        // Keyed on the BARE id, in the BODY (`notebook/route.ts:226`).
        #expect(object["highlightId"] as? String == "entry-fail-closed")
        #expect(object["color"] as? String == "yellow")
        #expect(object["snippet"] as? String == "text")
    }

    @Test("a note create carrying its chapterNumber is dispatched; one without it is held before transport")
    @MainActor
    func noteCreateIsDispatchedWithItsChapter() async throws {
        // W3-NOTEBOOK replaces "a note create is refused before transport, not
        // dispatched": the W1-BE-NOTEBOOK POST creates notes (BACKEND=e37a8b2,
        // `parseNoteCreateInput`). A reader note whose chapter is unknown is
        // still held — never guessed, never sent as a book-level note.
        _ = try resetCollectionJournal()
        let client = CollectionRecordingClient(
            responseJSON: "{\"entry\":{\"id\":\"note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a\"}}"
        )
        let engine = SyncEngine(apiClient: client, container: collectionRouteContainer)
        let withChapter = PendingMutation(
            userId: "account-a",
            kindRaw: MutationKind.notebookWrite.rawValue,
            payloadJSON: #"{"bookId":"book-a","chapterId":"chapter-a","chapterNumber":4,"type":"note","content":"new text"}"#
        )
        let withoutChapter = try PendingMutation.make(
            userId: "account-a",
            kind: .notebookWrite,
            payload: NotebookWritePayload(
                bookId: "book-a",
                chapterId: "chapter-a",
                type: "note",
                content: "new text"
            )
        )

        let sent = try await engine.dispatchMutation(SyncMutationSnapshot(from: withChapter))
        let held = try await engine.dispatchMutation(SyncMutationSnapshot(from: withoutChapter))

        #expect(sent == .applied)
        #expect(held == .quarantined(.unrepresentableOnDeployedContract))
        #expect(await client.methods == [.post])
        #expect(await client.paths == ["/book/me/notebook"])
    }
}

// MARK: - Fixtures

private actor CollectionRecordingClient: APIClientProtocol {
    private(set) var callCount = 0
    private(set) var paths: [String] = []
    private(set) var methods: [HTTPMethod] = []
    private(set) var queries: [[URLQueryItem]] = []
    private(set) var bodies: [Data] = []
    private let stubbedError: AppError?
    private let responseJSON: String

    init(
        stubbedError: AppError? = nil,
        responseJSON: String = "{\"entry\":{\"id\":\"highlight:entry-test\"}}"
    ) {
        self.stubbedError = stubbedError
        self.responseJSON = responseJSON
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        callCount += 1
        paths.append(endpoint.path)
        methods.append(endpoint.method)
        queries.append(endpoint.query)
        if let body = endpoint.httpBody { bodies.append(body) }
        if let stubbedError { throw stubbedError }
        return try JSONDecoder().decode(T.self, from: Data(responseJSON.utf8))
    }
}

// swiftlint:disable:next force_try
private let collectionRouteContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
private func resetCollectionJournal() throws -> ModelContext {
    let context = collectionRouteContainer.mainContext
    try context.delete(model: PendingMutation.self)
    try context.delete(model: LocalAnnotation.self)
    try context.save()
    return context
}

@MainActor
private func insertPendingDelete(in context: ModelContext) {
    let annotation = LocalAnnotation(
        annotationId: "fail-closed-delete",
        bookId: "book-a",
        chapterId: "chapter-a",
        type: "note",
        content: "private note",
        syncState: LocalAnnotationSyncState.pendingDelete.rawValue,
        serverEntryId: "entry-fail-closed"
    )
    // swiftlint:disable:next force_try
    let mutation = try! PendingMutation.make(
        mutationId: AnnotationMutationID.delete(localAnnotationId: annotation.annotationId),
        userId: "account-a",
        kind: .notebookDelete,
        payload: NotebookDeletePayload(
            localAnnotationId: annotation.annotationId,
            serverEntryId: "entry-fail-closed"
        )
    )
    context.insert(annotation)
    context.insert(mutation)
}

@MainActor
private func fetchCollectionMutation(
    _ mutationID: String,
    from context: ModelContext
) -> PendingMutation? {
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}

@MainActor
private func fetchCollectionAnnotation(
    _ annotationID: String,
    from context: ModelContext
) -> LocalAnnotation? {
    let descriptor = FetchDescriptor<LocalAnnotation>(
        predicate: #Predicate { $0.annotationId == annotationID }
    )
    return try? context.fetch(descriptor).first
}
