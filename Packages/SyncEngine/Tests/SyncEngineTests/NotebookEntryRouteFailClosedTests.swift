import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// WP-NOTE-02 — the entry-scoped notebook routes do not exist on the deployed
/// backend, so the app must not send requests to them.
///
/// Verified against the read-only backend reference at `ef6f6a7ee`:
/// `app/app/api/book/me/notebook/` contains `route.ts` and nothing else. There is
/// no `[entryId]` segment on disk, so both
/// `DELETE /book/me/notebook/{entryId}` and `PATCH /book/me/notebook/{entryId}`
/// resolve to **no handler**.
///
/// `SyncEngine` is the only production dispatcher for reader annotations
/// (`LiveAnnotationRepository` performs no transport), so this is the surface a
/// user actually reaches — not the `EngagementFeature` notebook hub, which has no
/// production construction site at this revision.
///
/// A request that can only 404 is not a write attempt. The engine therefore:
/// * sends nothing,
/// * retains the journal row in quarantine (held, counted, never deleted),
/// * leaves the stored payload bytes untouched, and
/// * restores the hidden local row, because an unconfirmed delete is *unknown*,
///   never *done* — the entry is still in the user's account.
@Suite("Notebook entry routes fail closed", .serialized)
struct NotebookEntryRouteFailClosedTests {

    @Test("a queued entry-scoped delete is never sent to the deployed backend")
    @MainActor
    func deployedDeleteIsNeverSent() async throws {
        let context = try resetFailClosedJournal()
        insertPendingDelete(in: context)
        try context.save()
        let client = FailClosedRecordingClient()
        let engine = SyncEngine(apiClient: client, container: failClosedContainer)

        await engine.drainAndWait(userId: "account-a")

        let verification = ModelContext(failClosedContainer)
        let mutation = try #require(fetchFailClosedMutation(
            "annotation-delete:fail-closed-delete",
            from: verification
        ))
        #expect(await client.callCount == 0)
        #expect(await client.paths.isEmpty)
        #expect(mutation.status == .quarantined)
        #expect(mutation.lastError == MutationQuarantineReason.routeUnavailable.safeCode)
        #expect(mutation.payloadJSON.contains("entry-fail-closed"))
    }

    @Test("a refused delete restores the entry instead of hiding it")
    @MainActor
    func refusedDeleteRestoresTheEntry() async throws {
        let context = try resetFailClosedJournal()
        insertPendingDelete(in: context)
        try context.save()
        let client = FailClosedRecordingClient()
        let engine = SyncEngine(apiClient: client, container: failClosedContainer)

        await engine.drainAndWait(userId: "account-a")

        let verification = ModelContext(failClosedContainer)
        let annotation = try #require(fetchFailClosedAnnotation(
            "fail-closed-delete",
            from: verification
        ))
        // The row is still on the server, so it must be visible again. Hiding it
        // would present a delete the app never performed as done.
        #expect(annotation.syncStatus == .synced)
        #expect(annotation.serverEntryId == "entry-fail-closed")
        #expect(annotation.content == "private note")
    }

    @Test("a queued entry-scoped note update is never sent to the deployed backend")
    @MainActor
    func deployedNoteUpdateIsNeverSent() async throws {
        _ = try resetFailClosedJournal()
        let client = FailClosedRecordingClient()
        let engine = SyncEngine(apiClient: client, container: failClosedContainer)
        let mutation = try PendingMutation.make(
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

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .quarantined(.routeUnavailable))
        #expect(await client.callCount == 0)
    }

    @Test("a queued entry-scoped highlight update is never sent to the deployed backend")
    @MainActor
    func deployedHighlightUpdateIsNeverSent() async throws {
        _ = try resetFailClosedJournal()
        let client = FailClosedRecordingClient()
        let engine = SyncEngine(apiClient: client, container: failClosedContainer)
        let mutation = try PendingMutation.make(
            userId: "account-a",
            kind: .highlightWrite,
            payload: HighlightWritePayload(
                entryId: "entry-fail-closed",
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

        #expect(outcome == .quarantined(.routeUnavailable))
        #expect(await client.callCount == 0)
    }

    @Test("a create is still dispatched — only the entry-scoped routes are refused")
    @MainActor
    func createIsStillDispatched() async throws {
        _ = try resetFailClosedJournal()
        let client = FailClosedRecordingClient()
        let engine = SyncEngine(apiClient: client, container: failClosedContainer)
        let mutation = try PendingMutation.make(
            userId: "account-a",
            kind: .notebookWrite,
            payload: NotebookWritePayload(
                bookId: "book-a",
                chapterId: "chapter-a",
                type: "note",
                content: "new text"
            )
        )

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .applied)
        #expect(await client.paths == ["/book/me/notebook"])
    }

    @Test("the entry-scoped routes dispatch once the backend serves them")
    @MainActor
    func entryRoutesDispatchWhenAvailable() async throws {
        let context = try resetFailClosedJournal()
        insertPendingDelete(in: context)
        try context.save()
        let client = FailClosedRecordingClient(responseJSON: "{\"deleted\":true}")
        let engine = SyncEngine(
            apiClient: client,
            container: failClosedContainer,
            notebookEntryRoutes: .available
        )

        await engine.drainAndWait(userId: "account-a")

        let verification = ModelContext(failClosedContainer)
        #expect(await client.paths == ["/book/me/notebook/entry-fail-closed"])
        #expect(fetchFailClosedAnnotation("fail-closed-delete", from: verification) == nil)
        #expect(fetchFailClosedMutation(
            "annotation-delete:fail-closed-delete",
            from: verification
        ) == nil)
    }
}

// MARK: - Fixtures

private actor FailClosedRecordingClient: APIClientProtocol {
    private(set) var callCount = 0
    private(set) var paths: [String] = []
    private let responseJSON: String

    init(responseJSON: String = "{\"entryId\":\"entry-test\"}") {
        self.responseJSON = responseJSON
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        callCount += 1
        paths.append(endpoint.path)
        return try JSONDecoder().decode(T.self, from: Data(responseJSON.utf8))
    }
}

// swiftlint:disable:next force_try
private let failClosedContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, configurations: configuration)
}()

@MainActor
private func resetFailClosedJournal() throws -> ModelContext {
    let context = failClosedContainer.mainContext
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
private func fetchFailClosedMutation(
    _ mutationID: String,
    from context: ModelContext
) -> PendingMutation? {
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}

@MainActor
private func fetchFailClosedAnnotation(
    _ annotationID: String,
    from context: ModelContext
) -> LocalAnnotation? {
    let descriptor = FetchDescriptor<LocalAnnotation>(
        predicate: #Predicate { $0.annotationId == annotationID }
    )
    return try? context.fetch(descriptor).first
}
