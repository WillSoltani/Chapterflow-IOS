import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// W3-NOTEBOOK (CL-075, Invariant 14) — one unsaved-writes count for every
/// notebook-family row the outbox holds, published per account only.
@Suite("Notebook unsaved-writes count", .serialized)
struct NotebookUnsavedCountTests {

    private typealias Fix = FirstClassNotebookFixtures

    @Test("the notebook-family unsaved count is this account's quarantined plus failed highlight, note, delete and saved-toggle rows")
    @MainActor
    func countsHeldAndFailedNotebookRowsPerAccount() async throws {
        let context = unsavedCountContainer.mainContext
        try context.delete(model: PendingMutation.self)
        let highlight = Fix.baseHighlightCreatePayload(localAnnotationId: "u-1", chapterId: "ch-1")
        context.insert(Fix.row("u-1", kind: .highlightWrite, payload: highlight,
                             status: .quarantined, lastError: "sync.quarantine.unrepresentable_on_deployed_contract"))
        context.insert(Fix.row("u-2", kind: .notebookWrite, payload: Fix.bookLevelAINotePayload,
                             status: .failed, lastError: "sync.failure.server"))
        context.insert(Fix.row("u-3", kind: .notebookDelete, payload: Fix.serverEntryDeletePayload(Fix.noteEntryId),
                             status: .failed, lastError: "sync.failure.offline"))
        context.insert(Fix.row("u-4", kind: .notebookWrite, payload: Fix.captureCreatePayload,
                             status: .quarantined, lastError: "sync.quarantine.terminal_retry_exhausted"))
        // The Notebook's saved toggle has no other producer: notebook-family.
        context.insert(Fix.row("u-8", kind: .savedToggle, payload: #"{"bookId":"b","saved":true}"#,
                             status: .failed, lastError: "sync.failure.server"))
        // Not counted: still owed but not failed, another kind, another account.
        context.insert(Fix.row("u-5", kind: .notebookWrite, payload: Fix.noteEditPayload))
        context.insert(Fix.row("u-6", kind: .progressCursor, payload: #"{"bookId":"b","chapterId":"c"}"#,
                             status: .quarantined, lastError: "sync.quarantine.malformed_payload"))
        context.insert(Fix.row("u-7", kind: .notebookWrite, payload: Fix.bookLevelAINotePayload,
                             status: .failed, userId: "account-b"))
        try context.save()
        let engine = SyncEngine(
            apiClient: FirstClassNotebookClient(answering: "{}"),
            container: unsavedCountContainer
        )

        #expect(try await engine.notebookUnsavedWriteCount(userId: Fix.account) == 5)
        #expect(try await engine.notebookUnsavedWriteCount(userId: "account-b") == 1)
        #expect(try await engine.notebookUnsavedWriteCount(userId: "account-c") == 0)
    }
}

// swiftlint:disable:next force_try
private let unsavedCountContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()
