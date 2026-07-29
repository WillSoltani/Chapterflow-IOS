import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import EngagementFeature

/// WP-NOTE-02 — what the reader typed must survive the write that failed.
///
/// A note edit made offline is applied optimistically and queued. If the replay
/// of that queued write is allowed to fail *quietly*, the reader is left looking
/// at their own edited text in a cache that the server has never seen: the app
/// shows a saved note that does not exist. That is the worst failure this
/// feature can have, and it is reachable today — the deployed backend exposes no
/// `/book/me/notebook/{entryId}` route at all, so every replayed note edit
/// answers 404.
@Suite("Notebook durability", .serialized)
struct NotebookDurabilityTests {

    @Test("a queued edit is retained, not dropped, when the replay is refused")
    func refusedReplayRetainsTheUsersText() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .offline
        )
        let repo = NotebookRepository(
            apiClient: client,
            accountId: "account-a",
            modelContainer: container
        )
        _ = try await repo.fetchEntries()

        let target = NotebookEntry.previewEntries[0]
        _ = try await repo.editEntry(
            entryId: target.entryId,
            content: "the sentence the reader actually wrote",
            tags: nil
        )
        #expect(await repo.pendingMutationCount == 1)

        // Reconnect: the route the client PATCHes does not exist on the deployed
        // backend, so the replay is refused. The queued write must survive it.
        await client.setMutationError(.notFound)
        await repo.drainPendingMutations()

        #expect(await repo.pendingMutationCount == 1)
        let queued = await repo.queuedEditContent(forEntryId: target.entryId)
        #expect(queued == "the sentence the reader actually wrote")
        // And it is still openly unsynced — never presented as saved.
        #expect(await repo.unsyncedEntryIds.contains(target.entryId))
    }

    @Test("a refused replay stops retrying at the ceiling but is still held")
    func exhaustedReplayIsHeldNotDeleted() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .offline
        )
        let repo = NotebookRepository(
            apiClient: client,
            accountId: "account-a",
            modelContainer: container
        )
        _ = try await repo.fetchEntries()
        let target = NotebookEntry.previewEntries[0]
        _ = try await repo.editEntry(entryId: target.entryId, content: "kept", tags: nil)

        await client.setMutationError(.notFound)
        await client.resetMutationCallCount()
        for _ in 0..<(PendingNotebookMutation.retryCeiling + 3) {
            await repo.drainPendingMutations()
        }

        #expect(await repo.pendingMutationCount == 1)
        #expect(await repo.blockedMutationCount == 1)
        #expect(await repo.queuedEditContent(forEntryId: target.entryId) == "kept")
        // Retries stopped at the ceiling instead of hammering the route forever.
        #expect(await client.mutationCallCount == PendingNotebookMutation.retryCeiling)
    }

    @Test("a server refusal of a live edit is surfaced, and the text is kept")
    func liveEditFailureSurfacesAndPreservesText() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .notFound
        )
        let repo = NotebookRepository(
            apiClient: client,
            accountId: "account-a",
            modelContainer: container
        )
        _ = try await repo.fetchEntries()
        let target = NotebookEntry.previewEntries[0]

        do {
            _ = try await repo.editEntry(entryId: target.entryId, content: "kept text", tags: nil)
            Issue.record("a refused edit must be reported, not swallowed")
        } catch AppError.notFound {
            // expected: the caller renders the designed error treatment
        }

        #expect(await repo.queuedEditContent(forEntryId: target.entryId) == "kept text")
        #expect(await repo.unsyncedEntryIds.contains(target.entryId))
    }

    @Test("account B never reads account A's cached notebook or queued writes")
    func accountSwitchDoesNotLeakNotes() async throws {
        let container = try makeNotebookContainer()
        let clientA = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .offline
        )
        let repoA = NotebookRepository(
            apiClient: clientA,
            accountId: "account-a",
            modelContainer: container
        )
        _ = try await repoA.fetchEntries()
        _ = try await repoA.editEntry(
            entryId: NotebookEntry.previewEntries[0].entryId,
            content: "account A private note",
            tags: nil
        )
        #expect(await repoA.pendingMutationCount == 1)

        // Sign out, sign in as B. B is offline, so anything B can see must come
        // from B's own durable state — of which there is none.
        let clientB = NotebookOfflineClient()
        let repoB = NotebookRepository(
            apiClient: clientB,
            accountId: "account-b",
            modelContainer: container
        )
        #expect(await repoB.pendingMutationCount == 0)
        #expect(await repoB.unsyncedEntryIds.isEmpty)
        do {
            _ = try await repoB.fetchEntries()
            Issue.record("account B must not read a notebook it has no state for")
        } catch AppError.offline {
            // expected: unknown, not "empty" and certainly not account A's notes
        }

        // B's arrival did not disturb A's durable state either.
        #expect(await repoA.pendingMutationCount == 1)
    }

    @Test("account B's drain cannot replay account A's queued writes")
    func accountBDrainDoesNotReplayAccountAWrites() async throws {
        let container = try makeNotebookContainer()
        let clientA = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .offline
        )
        let repoA = NotebookRepository(
            apiClient: clientA,
            accountId: "account-a",
            modelContainer: container
        )
        _ = try await repoA.fetchEntries()
        _ = try await repoA.editEntry(
            entryId: NotebookEntry.previewEntries[0].entryId,
            content: "account A private note",
            tags: nil
        )

        let clientB = NotebookScriptedClient(entries: [], mutationError: nil)
        let repoB = NotebookRepository(
            apiClient: clientB,
            accountId: "account-b",
            modelContainer: container
        )
        await repoB.drainPendingMutations()

        #expect(await clientB.mutationCallCount == 0)
        #expect(await repoA.pendingMutationCount == 1)
    }
}

// MARK: - Container

private func makeNotebookContainer() throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, configurations: configuration)
}

// MARK: - Clients

private struct DurabilityEntriesWrap: Encodable { let entries: [NotebookEntry] }
private struct DurabilitySavedWrap: Encodable { let savedBookIds: [String] }
private struct DurabilityPatchResp: Encodable {
    struct Inner: Encodable {
        let entryId: String
        let content: String?
        let tags: [String]?
        let updatedAt: String
    }
    let entry: Inner
}

/// Serves reads and lets the test script the mutation outcome mid-flight.
private actor NotebookScriptedClient: APIClientProtocol {
    private let entries: [NotebookEntry]
    private var mutationError: AppError?
    private(set) var mutationCallCount = 0

    init(entries: [NotebookEntry], mutationError: AppError?) {
        self.entries = entries
        self.mutationError = mutationError
    }

    func setMutationError(_ error: AppError?) {
        mutationError = error
    }

    func resetMutationCallCount() {
        mutationCallCount = 0
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if endpoint.method == .get {
            let data: Data
            switch endpoint.path {
            case "/book/me/saved":
                data = try JSONCoding.encoder.encode(DurabilitySavedWrap(savedBookIds: []))
            default:
                data = try JSONCoding.encoder.encode(DurabilityEntriesWrap(entries: entries))
            }
            return try JSONCoding.decoder.decode(T.self, from: data)
        }
        mutationCallCount += 1
        if let mutationError { throw mutationError }
        let data = try JSONCoding.encoder.encode(
            DurabilityPatchResp(
                entry: .init(
                    entryId: "x",
                    content: nil,
                    tags: nil,
                    updatedAt: "2026-07-29T00:00:00Z"
                )
            )
        )
        return try JSONCoding.decoder.decode(T.self, from: data)
    }
}

private struct NotebookOfflineClient: APIClientProtocol {
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw AppError.offline
    }
}
