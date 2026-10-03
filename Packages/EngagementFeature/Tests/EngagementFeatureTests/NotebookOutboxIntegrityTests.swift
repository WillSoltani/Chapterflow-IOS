import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import EngagementFeature

/// W3-NOTEBOOK (CR2-persistence-schema-and-data-actors-03) — no lost write under
/// concurrency, and unknown is not empty.
///
/// At the base the drain read the JSON queue, awaited each replay, and wrote the
/// rows it had read back over the key, erasing every row enqueued during the
/// awaits; an undecodable queue read as `[]` and the next write overwrote it.
/// The queue is now append-only `PendingMutation` rows, and the one place the
/// old blob is still read (the one-time migration) keeps an unreadable blob.
@Suite("Notebook outbox integrity", .serialized)
struct NotebookOutboxIntegrityTests {

    private typealias Support = NotebookUnifiedOutboxTests

    @Test("an edit enqueued while a drain awaits is still present afterwards")
    func editEnqueuedDuringADrainIsNotLost() async throws {
        let container = try Support.container()
        let server = Support.Server(entries: Support.entries)
        let (repo, engine) = Support.journaledRepo(server, container: container, connected: false)
        _ = try await repo.fetchEntries()
        #expect(try await repo.deleteEntry(entryId: Support.highlightId) == .queued)

        // A drain is on the wire with the delete, and held there.
        await server.hold()
        let drain = Task { await engine.drainAndWait(userId: Support.account) }
        while await server.waitingCount() == 0 { try await Task.sleep(for: .milliseconds(2)) }

        // The reader edits while that drain awaits.
        _ = try await repo.editEntry(entryId: Support.noteId, content: "typed during the drain", tags: [])
        await server.release()
        await drain.value

        // The drain's own row settled; the edit made during it is still owed.
        #expect(await repo.queuedEditContent(forEntryId: Support.noteId) == "typed during the drain")
        let rows = try Support.rows(in: container)
        #expect(rows.count == 1)
        #expect(try rows.first?.decodePayload(as: NotebookWritePayload.self).entryId == Support.noteId)

        // And the next pass sends it.
        await engine.drainAndWait(userId: Support.account)
        #expect(await server.mutations().last?.body?["content"] as? String == "typed during the drain")
        #expect(try Support.rows(in: container).isEmpty)
    }

    @Test("an undecodable legacy blob is kept byte-for-byte and reported")
    @MainActor
    func undecodableLegacyBlobIsKeptAndReportedUnknown() async throws {
        let container = try Support.container()
        let blob = #"[{"id":"l-1","kind":"editEntry","entryId":"note:x","updateContent":"half a row"#
        try Support.seedLegacyBlob(blob, in: container)
        let server = Support.Server(entries: Support.entries)

        let (repo, _) = Support.journaledRepo(server, container: container, connected: false)

        #expect(repo.legacyQueueState == .unreadable)
        #expect(try Support.legacyBlob(in: container) == blob)
        // Reported as unknown: never as zero, never as an empty queue.
        let measured = try #require(await repo.unsavedWrites())
        #expect(measured.unsaved == nil)
        let model = NotebookModel(repository: repo)
        await model.load().value
        #expect(model.blockedMutationCount == nil)

        // New writes go to the journal and never touch the blob.
        _ = try await repo.editEntry(entryId: Support.noteId, content: "new text", tags: [])
        #expect(try Support.legacyBlob(in: container) == blob)
        // A later session reads the same blob and still says unknown.
        let next = NotebookRepository(apiClient: server, accountId: Support.account, modelContainer: container)
        #expect(next.legacyQueueState == .unreadable)
        #expect(try Support.legacyBlob(in: container) == blob)
    }
}
