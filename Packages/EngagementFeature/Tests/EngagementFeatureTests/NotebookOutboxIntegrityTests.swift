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

        // The drain's own row settled, and the edit made during it was not lost.
        // W5-SYNC-RESILIENCE (CL-076, invariant 1): a pass sweeps again for rows
        // written behind its cursor, so the same pass sends the edit, with the
        // text the reader typed. At the base it waited for the next pass.
        #expect(await server.mutations().last?.body?["content"] as? String == "typed during the drain")
        #expect(try Support.rows(in: container).isEmpty)
        #expect(await repo.queuedEditContent(forEntryId: Support.noteId) == nil)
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

// MARK: - A journal read failure is unknown, never an empty journal (V3-08)
//
// At the base `journalRows` answered `[]` when the read threw, so every queued
// delete reappeared in the list and every unconfirmed edit lost its "pending"
// marker: unsent work drawn as saved. The read is replaced through
// `overrideJournalReadForTesting`, because an in-memory SwiftData fetch cannot be
// made to fail on demand.

@Suite("Notebook journal unreadable (V3-08)", .serialized)
struct NotebookJournalUnreadableTests {
    private struct Unreadable: Error {}
    private struct EntriesPage: Encodable { let entries: [NotebookEntry] }

    private static var deleted: NotebookEntry { NotebookEntry.previewEntries[0] }
    private static var edited: NotebookEntry { NotebookEntry.previewEntries[1] }

    private static let rows = [
        NotebookJournalRow(
            mutationId: "delete-1", kind: .notebookDelete, status: .pending, lastError: nil,
            createdAt: Date(timeIntervalSince1970: 1), editEntryId: nil, editContent: nil,
            deleteEntryId: NotebookEntry.previewEntries[0].entryId
        ),
        NotebookJournalRow(
            mutationId: "edit-1", kind: .notebookWrite, status: .failed, lastError: "sync.failure.offline",
            createdAt: Date(timeIntervalSince1970: 2), editEntryId: NotebookEntry.previewEntries[1].entryId,
            editContent: "what the reader wrote", deleteEntryId: nil
        ),
    ]

    private func makeRepository() async throws -> NotebookRepository {
        let schema = Schema(PersistenceSchema.liveModels)
        let container = try ModelStoreOpener.open(
            for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let client = MockAPIClient()
        try await client.setStub(EntriesPage(entries: NotebookEntry.previewEntries), for: "/book/me/notebook")
        return NotebookRepository(apiClient: client, accountId: "account-a", modelContainer: container, isConnected: { false })
    }

    @Test("after a read, a failing journal keeps the queued delete hidden and the edit pending")
    func failingJournalKeepsWhatItLastRead() async throws {
        let repository = try await makeRepository()
        let rows = Self.rows
        await repository.overrideJournalReadForTesting { rows }
        #expect(await repository.unsyncedEntryIds.contains(Self.edited.entryId))

        await repository.overrideJournalReadForTesting { throw Unreadable() }

        #expect(await repository.pendingMutationCount == 2, "unknown is not 0")
        #expect(await repository.unsyncedEntryIds.contains(Self.edited.entryId), "an unconfirmed edit drawn as saved")
        #expect(await repository.hiddenEntryIds.contains(Self.deleted.entryId))
        #expect(await repository.queuedEditContent(forEntryId: Self.edited.entryId) == "what the reader wrote")
        let listed = try await repository.fetchEntries(forceRefresh: true)
        #expect(!listed.contains { $0.entryId == Self.deleted.entryId }, "a queued delete reappeared in the list")
    }

    @Test("a journal never readable makes the list fail as unknown, never draws it without its pending state")
    func neverReadableJournalIsUnknown() async throws {
        let repository = try await makeRepository()
        await repository.overrideJournalReadForTesting { throw Unreadable() }

        #expect(await repository.pendingMutationCount == nil, "unknown, never 0")
        await #expect(throws: AppError.self) { try await repository.fetchEntries(forceRefresh: true) }
        #expect(await repository.cachedEntries() == nil)
    }
}
