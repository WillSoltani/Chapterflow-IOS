import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

@Suite("Annotation journal dispatch", .serialized)
struct AnnotationJournalDispatchTests {
    @Test("offline highlight survives relaunch, reconciles, tombstones, and confirms delete")
    @MainActor
    func hermeticOfflineRelaunchReconnectDeleteFlow() async throws {
        let context = try resetAnnotationJournal()
        insertHighlightCreate(in: context)
        try context.save()

        let relaunchedPending = ModelContext(annotationJournalContainer)
        let pendingAnnotation = try #require(fetchAnnotation(
            "annotation-highlight",
            from: relaunchedPending
        ))
        #expect(pendingAnnotation.syncStatus == .pending)
        #expect(fetchMutation(
            "annotation-create:annotation-highlight",
            from: relaunchedPending
        ) != nil)

        let createClient = AnnotationRecordingClient(
            responseJSON: "{\"entry\":{\"id\":\"highlight:entry-highlight\"}}"
        )
        let createEngine = SyncEngine(
            apiClient: createClient,
            container: annotationJournalContainer
        )
        await createEngine.drainAndWait(userId: "account-a")

        let reconciledContext = ModelContext(annotationJournalContainer)
        let reconciled = try #require(fetchAnnotation(
            "annotation-highlight",
            from: reconciledContext
        ))
        #expect(reconciled.serverEntryId == "entry-highlight")
        #expect(reconciled.syncStatus == .synced)
        #expect(fetchMutation(
            "annotation-create:annotation-highlight",
            from: reconciledContext
        ) == nil)

        reconciled.syncStatus = .pendingDelete
        reconciledContext.insert(try makeDeleteMutation(
            localAnnotationID: reconciled.annotationId,
            serverEntryID: "entry-highlight"
        ))
        try reconciledContext.save()

        let relaunchedDelete = ModelContext(annotationJournalContainer)
        let pendingDelete = LocalAnnotationSyncState.pendingDelete.rawValue
        let visibleDescriptor = FetchDescriptor<LocalAnnotation>(
            predicate: #Predicate { $0.syncState != pendingDelete }
        )
        #expect(try relaunchedDelete.fetch(visibleDescriptor).isEmpty)
        #expect(fetchAnnotation("annotation-highlight", from: relaunchedDelete)?.syncStatus == .pendingDelete)
        #expect(fetchMutation(
            "annotation-delete:annotation-highlight",
            from: relaunchedDelete
        ) != nil)

        let deleteClient = AnnotationRecordingClient(responseJSON: "{\"deleted\":true}")
        let deleteEngine = SyncEngine(
            apiClient: deleteClient,
            container: annotationJournalContainer
        )
        await deleteEngine.drainAndWait(userId: "account-a")

        let removedContext = ModelContext(annotationJournalContainer)
        #expect(fetchAnnotation("annotation-highlight", from: removedContext) == nil)
        #expect(fetchMutation(
            "annotation-delete:annotation-highlight",
            from: removedContext
        ) == nil)
        #expect(await createClient.endpoints.first?.method == .post)
        #expect(await deleteClient.endpoints.first?.method == .delete)
        // Flipped by WP-CONTRACT-03 — see notebook/route.ts:239-249.
        #expect(await deleteClient.endpoints.first?.path == "/book/me/notebook")
        #expect(await deleteClient.endpoints.first?.query
            == [URLQueryItem(name: "id", value: "entry-highlight")])
    }

    @Test("successful notebook create reconciles local ID before mutation removal")
    @MainActor
    func successfulCreateReconcilesBeforeRemoval() async throws {
        let context = try resetAnnotationJournal()
        insertNotebookCreate(in: context)
        try context.save()
        let client = AnnotationRecordingClient(
            responseJSON: "{\"entry\":{\"id\":\"highlight:entry-created\"}}"
        )
        let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

        await engine.drainAndWait(userId: "account-a")

        let verificationContext = ModelContext(annotationJournalContainer)
        let annotation = try #require(fetchAnnotation(
            "annotation-create",
            from: verificationContext
        ))
        #expect(annotation.serverEntryId == "entry-created")
        #expect(annotation.syncStatus == .synced)
        #expect(fetchMutation(
            "annotation-create:annotation-create",
            from: verificationContext
        ) == nil)
        #expect(await client.callCount == 1)
    }

    @Test("a create the deployed route cannot serve is held without transport")
    @MainActor
    func unservableCreatesAreHeldWithoutTransport() async throws {
        // Two permanently unservable creates:
        //  - a note: POST /book/me/notebook creates highlights only, 400
        //    unsupported_type (notebook-highlights-core.ts:178-185);
        //  - a highlight in today's stored shape: no integer chapterNumber, 400
        //    invalid_input (notebook-highlights-core.ts:156-161).
        // Neither may reach the wire, and neither may be reported applied: the
        // row is held, counted, and left recoverable for the routed fix.
        let cases: [(String, @MainActor (ModelContext) -> Void)] = [
            ("annotation-note", insertNoteCreate(in:)),
            ("annotation-chapterless", insertChapterlessHighlightCreate(in:)),
        ]
        for (annotationId, insert) in cases {
            let context = try resetAnnotationJournal()
            insert(context)
            try context.save()
            let client = AnnotationRecordingClient()
            let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

            await engine.drainAndWait(userId: "account-a")

            let verificationContext = ModelContext(annotationJournalContainer)
            let mutation = try #require(fetchMutation(
                AnnotationMutationID.create(localAnnotationId: annotationId),
                from: verificationContext
            ))
            #expect(await client.callCount == 0)
            #expect(mutation.status == .quarantined)
            let annotation = try #require(fetchAnnotation(annotationId, from: verificationContext))
            #expect(annotation.serverEntryId == nil)
            #expect(annotation.syncStatus == .pending)
        }
    }

    @Test("missing local create retains mutation without transport")
    @MainActor
    func missingLocalCreateRetainsMutation() async throws {
        let context = try resetAnnotationJournal()
        let payload = NotebookWritePayload(
            localAnnotationId: "missing-annotation",
            bookId: "book-a",
            chapterId: "chapter-a",
            type: "note",
            content: "private note"
        )
        context.insert(try PendingMutation.make(
            mutationId: "annotation-create:missing-annotation",
            userId: "account-a",
            kind: .notebookWrite,
            payload: payload
        ))
        try context.save()
        let client = AnnotationRecordingClient()
        let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

        await engine.drainAndWait(userId: "account-a")

        let verificationContext = ModelContext(annotationJournalContainer)
        let retained = try #require(fetchMutation(
            "annotation-create:missing-annotation",
            from: verificationContext
        ))
        #expect(retained.status == .failed)
        #expect(await client.callCount == 0)
    }

    @Test("create reconciliation preserves pending delete and queues delete")
    @MainActor
    func createReconciliationQueuesRequestedDelete() async throws {
        let context = try resetAnnotationJournal()
        insertNotebookCreate(syncState: .pendingDelete, in: context)
        try context.save()
        let client = AnnotationRecordingClient(
            // The pass now reaches the delete it journals (CL-076), so the row
            // under test is kept by refusing that DELETE.
            deleteError: .forbidden,
            responseJSON: "{\"entry\":{\"id\":\"highlight:entry-created\"}}"
        )
        let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

        await engine.drainAndWait(userId: "account-a")

        let verificationContext = ModelContext(annotationJournalContainer)
        let annotation = try #require(fetchAnnotation(
            "annotation-create",
            from: verificationContext
        ))
        let deleteMutation = try #require(fetchMutation(
            "annotation-delete:annotation-create",
            from: verificationContext
        ))
        #expect(annotation.serverEntryId == "entry-created")
        #expect(annotation.syncStatus == .pendingDelete)
        #expect(deleteMutation.kind == .notebookDelete)
        #expect(fetchMutation(
            "annotation-create:annotation-create",
            from: verificationContext
        ) == nil)
    }

    @Test("the delete a create's reconciliation journals goes out in the same pass, after the create")
    @MainActor
    func reconciledDeleteDrainsInTheSamePass() async throws {
        let context = try resetAnnotationJournal()
        insertNotebookCreate(syncState: .pendingDelete, in: context)
        try context.save()
        let client = AnnotationRecordingClient(
            responseJSON: "{\"entry\":{\"id\":\"highlight:entry-create\"},\"ok\":true}"
        )
        let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

        await engine.drainAndWait(userId: "account-a")

        #expect(await client.endpoints.map(\.method) == [.post, .delete])
        let verificationContext = ModelContext(annotationJournalContainer)
        #expect(fetchAnnotation("annotation-create", from: verificationContext) == nil)
        #expect(engine.status.phase == .idle)
    }

    @Test("network, auth, and server delete failures retain tombstone and mutation")
    @MainActor
    func deleteFailuresRemainDurable() async throws {
        let failures: [(AppError, MutationFailureCode)] = [
            (.offline, .offline),
            (.unauthenticated, .authentication),
            (.server(code: "server", message: "PRIVATE_MESSAGE", requestId: nil), .server),
        ]

        for (error, expectedCode) in failures {
            let context = try resetAnnotationJournal()
            insertAnnotationDelete(in: context)
            try context.save()
            let client = AnnotationRecordingClient(stubbedError: error)
            let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

            await engine.drainAndWait(userId: "account-a")

            let verificationContext = ModelContext(annotationJournalContainer)
            let annotation = try #require(fetchAnnotation(
                "annotation-delete",
                from: verificationContext
            ))
            let mutation = try #require(fetchMutation(
                "annotation-delete:annotation-delete",
                from: verificationContext
            ))
            #expect(annotation.syncStatus == .pendingDelete)
            #expect(mutation.status == .failed)
            #expect(mutation.lastError == expectedCode.rawValue)
            #expect(!(mutation.lastError?.contains("PRIVATE_MESSAGE") ?? true))
            #expect(await client.callCount >= 1)
        }
    }

    @Test("unknown notebook delete 404 remains a retained failure")
    @MainActor
    func notebookDelete404RemainsDurable() async throws {
        let context = try resetAnnotationJournal()
        insertAnnotationDelete(in: context)
        try context.save()
        let client = AnnotationRecordingClient(stubbedError: .notFound)
        // A 404 for an entry the server no longer knows about.
        let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

        await engine.drainAndWait(userId: "account-a")

        let verificationContext = ModelContext(annotationJournalContainer)
        let annotation = try #require(fetchAnnotation(
            "annotation-delete",
            from: verificationContext
        ))
        let mutation = try #require(fetchMutation(
            "annotation-delete:annotation-delete",
            from: verificationContext
        ))
        #expect(annotation.syncStatus == .pendingDelete)
        #expect(mutation.status == .failed)
        #expect(mutation.lastError == MutationFailureCode.notFound.rawValue)
        #expect(await client.callCount == 1)
    }

    @Test("cancelled notebook delete retains tombstone and mutation")
    @MainActor
    func cancelledNotebookDeleteRemainsDurable() async throws {
        let context = try resetAnnotationJournal()
        insertAnnotationDelete(in: context)
        try context.save()
        let client = AnnotationCancellationClient()
        let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

        await engine.triggerDrain(userId: "account-a")
        await client.waitUntilFirstCallStarts()
        let stopTask = Task { await engine.stop() }
        await client.waitUntilCancellationIsObserved()
        await client.releaseFirstCall()
        await stopTask.value

        let verificationContext = ModelContext(annotationJournalContainer)
        let annotation = try #require(fetchAnnotation(
            "annotation-delete",
            from: verificationContext
        ))
        let mutation = try #require(fetchMutation(
            "annotation-delete:annotation-delete",
            from: verificationContext
        ))
        #expect(annotation.syncStatus == .pendingDelete)
        #expect(mutation.status == .inflight)
        #expect(await client.callCount == 1)
    }

    @Test("confirmed delete uses exact endpoint before removing local state")
    @MainActor
    func confirmedDeleteRemovesLocalState() async throws {
        let context = try resetAnnotationJournal()
        insertAnnotationDelete(in: context)
        try context.save()
        let client = AnnotationRecordingClient(responseJSON: "{\"deleted\":true}")
        let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

        await engine.drainAndWait(userId: "account-a")

        let endpoints = await client.endpoints
        let verificationContext = ModelContext(annotationJournalContainer)
        #expect(endpoints.count == 1)
        #expect(endpoints.first?.method == .delete)
        // Flipped by WP-CONTRACT-03: this pinned "/book/me/notebook/entry-delete",
        // a path the deployed app does not serve. DELETE lives on the collection
        // route and reads the id from the query
        // (app/app/api/book/me/notebook/route.ts:239-249).
        #expect(endpoints.first?.path == "/book/me/notebook")
        #expect(endpoints.first?.query == [URLQueryItem(name: "id", value: "entry-delete")])
        #expect(fetchAnnotation("annotation-delete", from: verificationContext) == nil)
        #expect(fetchMutation(
            "annotation-delete:annotation-delete",
            from: verificationContext
        ) == nil)
    }

    @Test("account B cannot drain account A annotation mutations")
    @MainActor
    func accountDrainCannotCrossAccounts() async throws {
        let context = try resetAnnotationJournal()
        insertNotebookCreate(in: context)
        try context.save()
        let client = AnnotationRecordingClient()
        let engine = SyncEngine(apiClient: client, container: annotationJournalContainer)

        await engine.drainAndWait(userId: "account-b")

        let verificationContext = ModelContext(annotationJournalContainer)
        let mutation = try #require(fetchMutation(
            "annotation-create:annotation-create",
            from: verificationContext
        ))
        #expect(mutation.status == .pending)
        #expect(await client.callCount == 0)
    }
}

@MainActor
private func fetchMutation(_ mutationID: String, from context: ModelContext) -> PendingMutation? {
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}

@MainActor
private func fetchAnnotation(_ annotationID: String, from context: ModelContext) -> LocalAnnotation? {
    let descriptor = FetchDescriptor<LocalAnnotation>(
        predicate: #Predicate { $0.annotationId == annotationID }
    )
    return try? context.fetch(descriptor).first
}

/// A stored highlight-create payload as the routed drift-ledger fix
/// (`notebook.post`) will write it: today's `HighlightWritePayload` fields plus
/// the integer `chapterNumber` the deployed create route requires
/// (`notebook-highlights-core.ts:186-194`). It is encoded here rather than
/// through `HighlightWritePayload` because that type lives in
/// Packages/Persistence, outside the WP-CONTRACT-03 write roots; SyncDispatch
/// reads the key straight off the stored blob, so a row in this shape
/// dispatches with no further SyncEngine change.
struct ServableHighlightCreatePayload: Encodable {
    var localAnnotationId: String?
    let bookId: String
    let chapterId: String
    let chapterNumber: Int
    let variantKey: String
    let toneKey: String
    let blockIndex: Int
    let blockType: String
    let startChar: Int
    let endChar: Int
    let snippet: String
    let color: String
}
