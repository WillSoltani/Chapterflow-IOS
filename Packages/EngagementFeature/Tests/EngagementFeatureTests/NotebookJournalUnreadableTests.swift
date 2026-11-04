import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import EngagementFeature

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
