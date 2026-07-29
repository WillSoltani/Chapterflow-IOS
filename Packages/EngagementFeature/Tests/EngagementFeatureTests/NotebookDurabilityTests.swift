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
///
/// The cases in this suite that exercise the generic replay/retention machinery
/// construct the repository with ``NotebookRouteAvailability/entryRoutesAvailable``:
/// they describe the world in which those routes exist and must keep holding when
/// the backend ships them. `NotebookFailClosedTests` below covers what the client
/// does *today*, on the deployed contract — which is not to send the request at all.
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
            modelContainer: container,
            routes: .entryRoutesAvailable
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
            modelContainer: container,
            routes: .entryRoutesAvailable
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
            modelContainer: container,
            routes: .entryRoutesAvailable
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
            modelContainer: container,
            routes: .entryRoutesAvailable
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
            modelContainer: container,
            routes: .entryRoutesAvailable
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

// MARK: - Fail-closed against the deployed contract

/// WP-NOTE-02 — the client does not fire a request that can only 404.
///
/// The deployed backend (`ef6f6a7ee`) has no `[entryId]` route under
/// `app/app/api/book/me/notebook/`. A PATCH or DELETE to
/// `/book/me/notebook/{entryId}` therefore reaches no handler. Attempting it
/// anyway spends five guaranteed failures per edit and ends in exactly the same
/// place, so the default-constructed repository refuses up front, keeps the
/// reader's text, and reports the refusal.
@Suite("Notebook fail-closed on the deployed contract", .serialized)
struct NotebookFailClosedTests {

    private func makeDeployedRepo(
        _ container: ModelContainer,
        client: NotebookScriptedClient
    ) -> NotebookRepository {
        // No `routes:` argument — this is the production default.
        NotebookRepository(
            apiClient: client,
            accountId: "account-a",
            modelContainer: container
        )
    }

    @Test("an edit is never sent to the route that does not exist")
    func editIsNotSent() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(entries: NotebookEntry.previewEntries, mutationError: nil)
        let repo = makeDeployedRepo(container, client: client)
        _ = try await repo.fetchEntries()
        let target = NotebookEntry.previewEntries[0]

        do {
            _ = try await repo.editEntry(entryId: target.entryId, content: "kept text", tags: nil)
            Issue.record("a write with no route must be refused, not attempted")
        } catch NotebookMutationError.unsupportedByDeployedAPI {
            // expected
        }

        #expect(await client.mutationCallCount == 0)
        #expect(await repo.queuedEditContent(forEntryId: target.entryId) == "kept text")
        #expect(await repo.unsyncedEntryIds.contains(target.entryId))
    }

    @Test("a refused edit is parked at the ceiling, not retried five times")
    func refusedEditIsParkedImmediately() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(entries: NotebookEntry.previewEntries, mutationError: nil)
        let repo = makeDeployedRepo(container, client: client)
        _ = try await repo.fetchEntries()
        let target = NotebookEntry.previewEntries[0]
        _ = try? await repo.editEntry(entryId: target.entryId, content: "kept text", tags: nil)

        for _ in 0..<(PendingNotebookMutation.retryCeiling + 3) {
            await repo.drainPendingMutations()
        }

        #expect(await client.mutationCallCount == 0)
        #expect(await repo.pendingMutationCount == 1)
        #expect(await repo.blockedMutationCount == 1)
        // Blocked by the missing route, so no retry affordance is offered.
        #expect(await repo.retryableBlockedMutationCount == 0)
        #expect(await repo.queuedEditContent(forEntryId: target.entryId) == "kept text")
    }

    @Test("a refused delete leaves the entry on screen")
    func refusedDeleteKeepsTheEntry() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(entries: NotebookEntry.previewEntries, mutationError: nil)
        let repo = makeDeployedRepo(container, client: client)
        _ = try await repo.fetchEntries()
        let target = NotebookEntry.previewEntries[0]

        do {
            try await repo.deleteEntry(entryId: target.entryId)
            Issue.record("a delete with no route must be refused, not reported as done")
        } catch NotebookMutationError.unsupportedByDeployedAPI {
            // expected
        }

        #expect(await client.mutationCallCount == 0)
        let after = try await repo.fetchEntries()
        #expect(after.map(\.entryId).contains(target.entryId))
        #expect(await repo.unsyncedEntryIds.contains(target.entryId))
    }

    @Test("a row queued by an older build is parked without burning attempts")
    func legacyQueuedRowIsParkedNotHammered() async throws {
        let container = try makeNotebookContainer()
        // Queue through a repo that believes the routes exist (an older build)…
        let legacyClient = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .offline
        )
        let legacyRepo = NotebookRepository(
            apiClient: legacyClient,
            accountId: "account-a",
            modelContainer: container,
            routes: .entryRoutesAvailable
        )
        _ = try await legacyRepo.fetchEntries()
        _ = try await legacyRepo.editEntry(
            entryId: NotebookEntry.previewEntries[0].entryId,
            content: "written before the client knew better",
            tags: nil
        )

        // …then drain it on today's fail-closed client.
        let client = NotebookScriptedClient(entries: NotebookEntry.previewEntries, mutationError: nil)
        let repo = makeDeployedRepo(container, client: client)
        await repo.drainPendingMutations()

        #expect(await client.mutationCallCount == 0)
        #expect(await repo.pendingMutationCount == 1)
        #expect(await repo.blockedMutationCount == 1)
        #expect(
            await repo.queuedEditContent(forEntryId: NotebookEntry.previewEntries[0].entryId)
                == "written before the client knew better"
        )
    }

    @Test("a user retry re-arms a transient block but leaves a contract block parked")
    func retryOnlyRearmsWhatCanLand() async throws {
        let container = try makeNotebookContainer()
        // A saved-toggle blocked by a transient server failure IS retryable; the
        // saved route exists on the deployed backend.
        let client = NotebookScriptedClient(entries: [], mutationError: .offline)
        let repo = makeDeployedRepo(container, client: client)
        _ = try await repo.toggleSaved(bookId: "atomic-habits", saved: true)

        await client.setMutationError(.server(code: "boom", message: "", requestId: nil))
        for _ in 0..<PendingNotebookMutation.retryCeiling {
            await repo.drainPendingMutations()
        }
        #expect(await repo.blockedMutationCount == 1)
        #expect(await repo.retryableBlockedMutationCount == 1)

        // The server recovers and the user taps Try Again.
        await client.setMutationError(nil)
        await repo.retryBlockedMutations()
        #expect(await repo.pendingMutationCount == 0)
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
