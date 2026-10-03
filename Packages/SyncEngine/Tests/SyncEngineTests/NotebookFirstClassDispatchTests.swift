import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// W3-NOTEBOOK (CL-001, client half of CL-100) — notes, bookmarks and captures go
/// on the wire as first-class notebook entries, through the one outbox.
///
/// Contract: `POST /book/me/notebook` at BACKEND=e37a8b2602c38dc461b45952c39a3bb71e2e9e05
/// (`app/app/api/book/me/notebook/route.ts` POST; `_lib/notebook-entries-core.ts`
/// `parseNoteCreateInput` / `parseBookmarkCreateInput` / `parseCaptureCreateInput`,
/// lines 219-310): a note takes `chapterNumber` integer or null (book-level), a
/// bookmark requires it, a capture carries `captureId`/`kind`/`content`/`capturedAt`.
/// Every create type runs under the `Idempotency-Key` the client sends (registry
/// `notebook.post` idempotencyNotes), and a repeat bookmark or capture answers 200
/// with the stored entry. PATCH of `note:<uuid>` takes `{ id, content, tags }`;
/// DELETE `?id=` takes a verbatim first-class id.
///
/// Every row here is stored JSON in the producer's shape (see
/// ``FirstClassNotebookFixtures``) and every answer is a registry fixture.
@Suite("Notebook first-class dispatch", .serialized)
struct NotebookFirstClassDispatchTests {

    private typealias Fix = FirstClassNotebookFixtures

    // swiftlint:disable:next line_length
    @Test("a note (chapterNumber 3 and null) and a bookmark create each POST /book/me/notebook once with the W1 body and Idempotency-Key = mutationId, record the returned note:/bookmark: id, and a 200 repeat bookmark counts as confirmed")
    @MainActor
    func firstClassCreatesReachTransportOnce() async throws {
        let context = try resetFirstClassJournal()
        context.insert(Fix.readerAnnotation("fc-note", type: "note"))
        context.insert(Fix.readerAnnotation("fc-bookmark", type: "bookmark"))
        context.insert(Fix.readerAnnotation("fc-bookmark-repeat", type: "bookmark"))
        context.insert(Fix.row(
            "annotation-create:fc-note", kind: .notebookWrite,
            payload: Fix.readerNoteCreatePayload(localAnnotationId: "fc-note", chapterNumber: 3)
        ))
        context.insert(Fix.row("ai-save:fc", kind: .notebookWrite, payload: Fix.bookLevelAINotePayload))
        context.insert(Fix.row(
            "annotation-create:fc-bookmark", kind: .notebookWrite,
            payload: Fix.readerBookmarkCreatePayload(localAnnotationId: "fc-bookmark", chapterNumber: 3)
        ))
        context.insert(Fix.row(
            "annotation-create:fc-bookmark-repeat", kind: .notebookWrite,
            payload: Fix.readerBookmarkCreatePayload(localAnnotationId: "fc-bookmark-repeat", chapterNumber: 3)
        ))
        try context.save()
        let client = FirstClassNotebookClient { endpoint in
            let body = (try? JSONSerialization.jsonObject(with: endpoint.httpBody ?? Data())) as? [String: Any]
            switch body?["type"] as? String {
            case "bookmark": return .success(Fix.bookmarkCreateResponse)
            case "note" where body?["chapterNumber"] is NSNull: return .success(Fix.bookLevelNoteCreateResponse)
            default: return .success(Fix.noteCreateResponse)
            }
        }
        let engine = SyncEngine(apiClient: client, container: firstClassContainer)

        await engine.drainAndWait(userId: Fix.account)

        let endpoints = await client.endpoints
        #expect(endpoints.count == 4)   // once each, no second pass, no refusal
        #expect(endpoints.allSatisfy { $0.method == .post && $0.path == "/book/me/notebook" })
        #expect(Set(endpoints.compactMap(\.idempotencyKey)) == [
            "annotation-create:fc-note", "ai-save:fc",
            "annotation-create:fc-bookmark", "annotation-create:fc-bookmark-repeat",
        ])
        let bodies = try endpoints.map(firstClassBodyObject)
        let note = try #require(bodies.first { $0["type"] as? String == "note" && $0["chapterNumber"] as? Int == 3 })
        #expect(Set(note.keys) == ["type", "bookId", "chapterNumber", "content", "tags", "snippet", "color", "anchor"])
        #expect(note["content"] as? String == "Make the cue obvious.")
        #expect(note["tags"] as? [String] == [])
        let anchor = try #require(note["anchor"] as? [String: Any])
        #expect(Set(anchor.keys) == ["variant", "tone", "blockType", "blockIndex", "startChar", "endChar"])
        let bookLevel = try #require(bodies.first { $0["chapterNumber"] is NSNull })
        #expect(Set(bookLevel.keys) == ["type", "bookId", "chapterNumber", "content", "tags"])
        #expect(bookLevel["type"] as? String == "note")
        #expect(bookLevel["tags"] as? [String] == ["ai-answer"])
        let bookmarks = bodies.filter { $0["type"] as? String == "bookmark" }
        #expect(bookmarks.count == 2)
        for bookmark in bookmarks {
            #expect(Set(bookmark.keys) == ["type", "bookId", "chapterNumber", "snippet"])
            #expect(bookmark["chapterNumber"] as? Int == 3)
        }

        let verification = ModelContext(firstClassContainer)
        #expect(try verification.fetchCount(FetchDescriptor<PendingMutation>()) == 0)
        let noteRow = try #require(fetchFirstClassAnnotation("fc-note", from: verification))
        #expect(noteRow.serverEntryId == Fix.noteEntryId)   // verbatim, not stripped
        #expect(noteRow.syncStatus == .synced)
        for id in ["fc-bookmark", "fc-bookmark-repeat"] {
            let row = try #require(fetchFirstClassAnnotation(id, from: verification))
            #expect(row.serverEntryId == Fix.bookmarkEntryId)
            #expect(row.syncStatus == .synced)
        }
    }

    @Test("a 4xx create answer is held under the terminal policy: never applied, never deleted")
    @MainActor
    func refusedCreateIsHeld() async throws {
        // A backend that has not deployed W1-BE-NOTEBOOK answers a note create
        // with 400 unsupported_type. The row must survive as owed work.
        let context = try resetFirstClassJournal()
        context.insert(Fix.readerAnnotation("fc-refused", type: "note"))
        context.insert(Fix.row(
            "annotation-create:fc-refused", kind: .notebookWrite,
            payload: Fix.readerNoteCreatePayload(localAnnotationId: "fc-refused", chapterNumber: 3)
        ))
        try context.save()
        let client = FirstClassNotebookClient { _ in .failure(.invalidInput("unsupported_type")) }
        let engine = SyncEngine(apiClient: client, container: firstClassContainer)

        await engine.drainAndWait(userId: Fix.account)

        #expect(await client.callCount == 1)
        let verification = ModelContext(firstClassContainer)
        let row = try #require(fetchFirstClassMutation("annotation-create:fc-refused", from: verification))
        #expect(row.status == .failed || row.status == .quarantined)
        #expect(row.mutationId == "annotation-create:fc-refused")
        let annotation = try #require(fetchFirstClassAnnotation("fc-refused", from: verification))
        #expect(annotation.serverEntryId == nil)
        #expect(annotation.syncStatus != .synced)
    }

    @Test("a reader note with no chapterNumber is held before transport, never sent as a book-level note")
    @MainActor
    func chapterlessReaderNoteIsHeld() async throws {
        let context = try resetFirstClassJournal()
        context.insert(Fix.readerAnnotation("fc-unresolved", type: "note"))
        context.insert(Fix.row(
            "annotation-create:fc-unresolved", kind: .notebookWrite,
            payload: Fix.readerNoteCreatePayload(localAnnotationId: "fc-unresolved", chapterNumber: nil)
        ))
        try context.save()
        let client = FirstClassNotebookClient(answering: Fix.bookLevelNoteCreateResponse)
        let engine = SyncEngine(apiClient: client, container: firstClassContainer)

        await engine.drainAndWait(userId: Fix.account)

        #expect(await client.callCount == 0)
        let verification = ModelContext(firstClassContainer)
        let row = try #require(fetchFirstClassMutation("annotation-create:fc-unresolved", from: verification))
        #expect(row.status == .quarantined)
        #expect(row.lastError == MutationQuarantineReason.unrepresentableOnDeployedContract.safeCode)
    }

    @Test("a capture create POSTs the W1 capture body once and records capture:<id> as confirmed for its account only")
    @MainActor
    func captureCreateIsSentAndRecorded() async throws {
        let context = try resetFirstClassJournal()
        context.insert(Fix.row("capture-create:fc", kind: .notebookWrite, payload: Fix.captureCreatePayload))
        try context.save()
        let client = FirstClassNotebookClient(answering: Fix.captureCreateResponse)
        let engine = SyncEngine(apiClient: client, container: firstClassContainer)

        await engine.drainAndWait(userId: Fix.account)
        await engine.drainAndWait(userId: Fix.account)

        let endpoints = await client.endpoints
        #expect(endpoints.count == 1)
        let endpoint = try #require(endpoints.first)
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/notebook")
        #expect(endpoint.idempotencyKey == "capture-create:fc")
        let body = try firstClassBodyObject(endpoint)
        #expect(Set(body.keys) == [
            "type", "captureId", "kind", "content", "sourceTitle", "capturedAt", "bookId", "chapterNumber",
        ])
        #expect(body["type"] as? String == "capture")
        #expect(body["captureId"] as? String == Fix.captureId)
        #expect(body["kind"] as? String == "text")
        #expect(body["capturedAt"] as? String == "2026-10-01T11:58:00.000Z")
        #expect(body["bookId"] is NSNull)
        #expect(body["chapterNumber"] is NSNull)

        let verification = ModelContext(firstClassContainer)
        #expect(fetchFirstClassMutation("capture-create:fc", from: verification) == nil)
        let held = MutationOutcomeLedger.record(
            for: MutationOutcomeSubject(userId: Fix.account, kind: .notebookWrite, subjectId: "capture:\(Fix.captureId)"),
            in: verification
        )
        #expect(held?.wasApplied == true)
        #expect(MutationOutcomeLedger.record(
            for: MutationOutcomeSubject(userId: "account-b", kind: .notebookWrite, subjectId: "capture:\(Fix.captureId)"),
            in: verification
        ) == nil)
    }

    @Test("a note text edit of note:<uuid> PATCHes exactly { id, content, tags } once")
    @MainActor
    func firstClassNoteEditIsPatched() async throws {
        let context = try resetFirstClassJournal()
        context.insert(Fix.row("note-edit:fc", kind: .notebookWrite, payload: Fix.noteEditPayload))
        try context.save()
        let client = FirstClassNotebookClient(answering: Fix.noteCreateResponse)
        let engine = SyncEngine(apiClient: client, container: firstClassContainer)

        await engine.drainAndWait(userId: Fix.account)

        let endpoint = try #require(await client.endpoints.first)
        #expect(await client.callCount == 1)
        #expect(endpoint.method == .patch)
        #expect(endpoint.path == "/book/me/notebook")
        #expect(endpoint.idempotencyKey == "note-edit:fc")
        let body = try firstClassBodyObject(endpoint)
        #expect(Set(body.keys) == ["id", "content", "tags"])
        #expect(body["id"] as? String == Fix.noteEntryId)
        #expect(body["content"] as? String == "Make the cue obvious and easy.")
        #expect(fetchFirstClassMutation("note-edit:fc", from: ModelContext(firstClassContainer)) == nil)
    }

    @Test("a delete of a server entry with no local annotation goes out by verbatim id")
    @MainActor
    func serverEntryDeleteIsVerbatim() async throws {
        let context = try resetFirstClassJournal()
        let ids = [Fix.noteEntryId, Fix.bookmarkEntryId, "capture:\(Fix.captureId)"]
        for (index, id) in ids.enumerated() {
            context.insert(Fix.row(
                "entry-delete:\(index)", kind: .notebookDelete,
                payload: Fix.serverEntryDeletePayload(id),
                createdAt: Date(timeIntervalSince1970: TimeInterval(index))
            ))
        }
        try context.save()
        let client = FirstClassNotebookClient(answering: #"{"deleted":true}"#)
        let engine = SyncEngine(apiClient: client, container: firstClassContainer)

        await engine.drainAndWait(userId: Fix.account)

        let endpoints = await client.endpoints
        #expect(endpoints.map(\.method) == [.delete, .delete, .delete])
        #expect(Set(endpoints.flatMap(\.query)) == Set(ids.map { URLQueryItem(name: "id", value: $0) }))
        #expect(try ModelContext(firstClassContainer).fetchCount(FetchDescriptor<PendingMutation>()) == 0)
    }
}

// MARK: - Store

// swiftlint:disable:next force_try
private let firstClassContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
private func resetFirstClassJournal() throws -> ModelContext {
    let context = firstClassContainer.mainContext
    try context.delete(model: PendingMutation.self)
    try context.delete(model: LocalAnnotation.self)
    try context.delete(model: CachedKeyValue.self)
    try context.save()
    return context
}

@MainActor
private func fetchFirstClassMutation(_ id: String, from context: ModelContext) -> PendingMutation? {
    try? context.fetch(FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.mutationId == id })).first
}

@MainActor
private func fetchFirstClassAnnotation(_ id: String, from context: ModelContext) -> LocalAnnotation? {
    try? context.fetch(FetchDescriptor<LocalAnnotation>(predicate: #Predicate { $0.annotationId == id })).first
}
