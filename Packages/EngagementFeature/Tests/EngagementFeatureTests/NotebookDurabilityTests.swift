import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import EngagementFeature

/// WP-NOTE-02, corrected by WP-READTIME-01 — what the reader did must survive the
/// write that failed.
///
/// A write made offline is applied optimistically and queued. If the replay of
/// that queued write is allowed to fail *quietly*, the reader is left looking at
/// state the server has never seen: the app shows a saved change that does not
/// exist. That is the worst failure this feature can have.
///
/// This suite exercises the generic replay/retention machinery over a write the
/// deployed backend really serves — a HIGHLIGHT delete
/// (`DELETE /book/me/notebook?id=`, `notebook/route.ts:239-253`). WP-NOTE-02 used
/// note edits here on the premise that no notebook mutation route existed at all,
/// and had to opt into a fictional `entryRoutesAvailable` world to reach the
/// machinery. `NotebookUnrepresentableWriteTests` below covers the writes the
/// deployed contract genuinely cannot express.
@Suite("Notebook durability", .serialized)
struct NotebookDurabilityTests {

    @Test("a queued delete is retained, not dropped, when the replay fails")
    func failedReplayRetainsTheQueuedWrite() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .offline
        )
        let repo = makeJournaledRepo(
            client, accountId: "account-a", container: container, connected: false
        )
        _ = try await repo.fetchEntries()

        let target = highlightEntry
        try await repo.deleteEntry(entryId: target.entryId)
        #expect(await repo.pendingMutationCount == 1)

        // Reconnect into a server that is still failing. The queued intent must
        // survive it rather than being dropped as a silent success.
        await client.setMutationError(.server(code: "boom", message: "", requestId: nil))
        await repo.drainPendingMutations()

        #expect(await repo.pendingMutationCount == 1)
        #expect(await client.mutationCallCount >= 1)
    }

    @Test("a queued edit is retained, and never presented as saved")
    func refusedEditRetainsTheUsersText() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: nil
        )
        let repo = makeJournaledRepo(
            client, accountId: "account-a", container: container, connected: true
        )
        _ = try await repo.fetchEntries()

        let target = NotebookEntry.previewEntries[0]
        _ = try? await repo.editEntry(
            entryId: target.entryId,
            content: "the sentence the reader actually wrote",
            tags: nil
        )
        #expect(await repo.pendingMutationCount == 1)

        await repo.drainPendingMutations()

        #expect(await repo.pendingMutationCount == 1)
        let queued = await repo.queuedEditContent(forEntryId: target.entryId)
        #expect(queued == "the sentence the reader actually wrote")
        // And it is still openly unsynced — never presented as saved.
        #expect(await repo.unsyncedEntryIds.contains(target.entryId))
    }

    @Test("a failing replay stops retrying at the ceiling but is still held")
    func exhaustedReplayIsHeldNotDeleted() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .offline
        )
        let repo = makeJournaledRepo(
            client, accountId: "account-a", container: container, connected: false
        )
        _ = try await repo.fetchEntries()
        try await repo.deleteEntry(entryId: highlightEntry.entryId)

        await client.setMutationError(.notFound)
        await client.resetMutationCallCount()
        for _ in 0..<(SyncEngine.terminalRetryCeiling + 3) {
            await repo.drainPendingMutations()
        }

        #expect(await repo.pendingMutationCount == 1)
        #expect(await repo.blockedMutationCount == 1)
        // A transport failure is transient, so the user is offered a retry.
        #expect(await repo.retryableBlockedMutationCount == 1)
        // Retries stopped at the ceiling instead of hammering the route forever.
        #expect(await client.mutationCallCount == SyncEngine.terminalRetryCeiling)
    }

    @Test("a server refusal of a live delete is surfaced, and the entry is kept")
    func liveDeleteFailureSurfacesAndKeepsTheEntry() async throws {
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .notFound
        )
        let repo = makeJournaledRepo(
            client, accountId: "account-a", container: container, connected: true
        )
        _ = try await repo.fetchEntries()

        do {
            try await repo.deleteEntry(entryId: highlightEntry.entryId)
            Issue.record("a refused delete must be reported, not swallowed")
        } catch AppError.notFound {
            // expected: the caller renders the designed error treatment
        }

        // An unconfirmed delete is UNKNOWN, never done: the entry stays on screen
        // and the intent stays queued.
        let after = try await repo.fetchEntries()
        #expect(after.map(\.entryId).contains(highlightEntry.entryId))
        #expect(await repo.pendingMutationCount == 1)
    }

    @Test("a highlight delete the server confirms actually lands")
    func confirmedHighlightDeleteLands() async throws {
        // The write WP-NOTE-02 refused outright. `DELETE /book/me/notebook?id=`
        // is served by the deployed collection route, so the reader deleting a
        // highlight from the notebook now deletes it for real.
        let container = try makeNotebookContainer()
        let client = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: nil
        )
        let repo = makeJournaledRepo(
            client, accountId: "account-a", container: container, connected: true
        )
        _ = try await repo.fetchEntries()

        try await repo.deleteEntry(entryId: highlightEntry.entryId)

        #expect(await client.mutationCallCount == 1)
        #expect(await client.lastMutationPath == "/book/me/notebook")
        #expect(await client.lastMutationMethod == .delete)
        // The bare id: the route resolves the stored `highlightId`, not the
        // namespaced form the GET projects.
        #expect(
            await client.lastMutationQuery == [URLQueryItem(name: "id", value: "entry-3")]
        )
        #expect(await repo.pendingMutationCount == 0)
        let cached = await repo.cachedEntries() ?? []
        #expect(!cached.map(\.entryId).contains(highlightEntry.entryId))
    }

    @Test("account B never reads account A's cached notebook or queued writes")
    func accountSwitchDoesNotLeakNotes() async throws {
        let container = try makeNotebookContainer()
        let clientA = NotebookScriptedClient(
            entries: NotebookEntry.previewEntries,
            mutationError: .offline
        )
        let repoA = makeJournaledRepo(
            clientA, accountId: "account-a", container: container, connected: false
        )
        _ = try await repoA.fetchEntries()
        // Refused by the contract, but still queued and still account A's.
        _ = try? await repoA.editEntry(
            entryId: NotebookEntry.previewEntries[0].entryId,
            content: "account A private note",
            tags: nil
        )
        #expect(await repoA.pendingMutationCount == 1)

        // Sign out, sign in as B. B is offline, so anything B can see must come
        // from B's own durable state — of which there is none.
        let clientB = NotebookOfflineClient()
        let repoB = makeJournaledRepo(
            clientB, accountId: "account-b", container: container, connected: false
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
        let repoA = makeJournaledRepo(
            clientA, accountId: "account-a", container: container, connected: false
        )
        _ = try await repoA.fetchEntries()
        // Refused by the contract, but still queued and still account A's.
        _ = try? await repoA.editEntry(
            entryId: NotebookEntry.previewEntries[0].entryId,
            content: "account A private note",
            tags: nil
        )

        let clientB = NotebookScriptedClient(entries: [], mutationError: nil)
        let repoB = makeJournaledRepo(
            clientB, accountId: "account-b", container: container, connected: false
        )
        await repoB.drainPendingMutations()

        #expect(await clientB.mutationCallCount == 0)
        #expect(await repoA.pendingMutationCount == 1)
    }
}

// MARK: - Fail-closed against the deployed contract

/// WP-READTIME-01 — the client does not fire a request the contract cannot carry.
///
/// `PATCH /book/me/notebook` exists, but it applies `color` / `snippet` /
/// `anchor` to a highlight and rejects a body carrying none of them
/// (`notebook-highlights-core.ts:208-221`); no deployed route updates a note's
/// `content` or `tags`, and no route deletes a derived note / bookmark /
/// commitment entry. Attempting either spends five guaranteed failures and ends
/// in exactly the same place, so the repository refuses up front, keeps the
/// reader's text, and reports the refusal.
@Suite("Notebook writes the deployed contract cannot express", .serialized)
struct NotebookUnrepresentableWriteTests {

    private func makeDeployedRepo(
        _ container: ModelContainer,
        client: NotebookScriptedClient,
        connected: Bool = true
    ) -> NotebookRepository {
        makeJournaledRepo(client, accountId: "account-a", container: container, connected: connected)
    }

    @Test("a note text edit is never sent, because no route can apply it")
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

        for _ in 0..<(SyncEngine.terminalRetryCeiling + 3) {
            await repo.drainPendingMutations()
        }

        #expect(await client.mutationCallCount == 0)
        #expect(await repo.pendingMutationCount == 1)
        #expect(await repo.blockedMutationCount == 1)
        // Blocked by the missing route, so no retry affordance is offered.
        #expect(await repo.retryableBlockedMutationCount == 0)
        #expect(await repo.queuedEditContent(forEntryId: target.entryId) == "kept text")
    }

    @Test("a delete of an entry the route cannot address leaves it on screen")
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
        let client = NotebookScriptedClient(entries: NotebookEntry.previewEntries, mutationError: nil)
        let repo = makeDeployedRepo(container, client: client)
        _ = try await repo.fetchEntries()
        _ = try? await repo.editEntry(
            entryId: NotebookEntry.previewEntries[0].entryId,
            content: "written before the client knew better",
            tags: nil
        )

        for _ in 0..<(SyncEngine.terminalRetryCeiling + 3) {
            await repo.drainPendingMutations()
        }

        #expect(await client.mutationCallCount == 0)
        #expect(await repo.pendingMutationCount == 1)
        #expect(await repo.blockedMutationCount == 1)
        #expect(
            await repo.queuedEditContent(forEntryId: NotebookEntry.previewEntries[0].entryId)
                == "written before the client knew better"
        )
    }

    @Test("a row parked by the WP-NOTE-02 build keeps its terminal status on disk")
    func legacyFailureCodeIsStillRecognisedAsTerminal() {
        // Rows already on disk carry `notebook.failure.route_unavailable`, written
        // when the client believed the collection route served no mutations. The
        // refusal is still terminal for those rows — the code changed, the fact
        // did not — so they must not sprout a retry affordance that cannot land.
        let legacy = PendingNotebookMutation(
            id: "legacy-row",
            kind: .editEntry,
            entryId: "entry-1",
            bookId: nil,
            updateContent: "written before the client knew better",
            updateTags: nil,
            savedValue: nil,
            createdAt: Date(),
            attemptCount: PendingNotebookMutation.retryCeiling,
            lastFailureCode: NotebookFailureCode.legacyRouteUnavailable
        )
        #expect(legacy.isBlocked)
        #expect(legacy.isBlockedByContract)

        let current = legacy.recordingFailure(NotebookFailureCode.unrepresentable)
        #expect(current.isBlockedByContract)
    }

    @Test("a user retry re-arms a transient block but leaves a contract block parked")
    func retryOnlyRearmsWhatCanLand() async throws {
        let container = try makeNotebookContainer()
        // A saved-toggle blocked by a transient server failure IS retryable; the
        // saved route exists on the deployed backend.
        let client = NotebookScriptedClient(entries: [], mutationError: .offline)
        let repo = makeDeployedRepo(container, client: client, connected: false)
        _ = try await repo.toggleSaved(bookId: "atomic-habits", saved: true)

        await client.setMutationError(.server(code: "boom", message: "", requestId: nil))
        for _ in 0..<SyncEngine.terminalRetryCeiling {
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

// MARK: - Fixtures

/// The one preview entry the deployed mutation routes can address: a HIGHLIGHT,
/// carrying the namespaced id the GET projects (`highlight:<id>`).
private var highlightEntry: NotebookEntry {
    // swiftlint:disable:next force_unwrapping
    NotebookEntry.previewEntries.first { $0.entryId.hasPrefix("highlight:") }!
}

// MARK: - Re-plumbed construction (W3-NOTEBOOK, CL-075)

/// A repository whose writes are journaled to `PendingMutation` and handed to a
/// `SyncEngine` over the SAME scripted client — the engine is the only
/// dispatcher now that the repository's private queue is retired. `connected`
/// is the path probe, set to what the scripted client says about writes.
private func makeJournaledRepo(
    _ client: some APIClientProtocol,
    accountId: String,
    container: ModelContainer,
    connected: Bool
) -> NotebookRepository {
    let engine = SyncEngine(apiClient: client, container: container)
    return NotebookRepository(
        apiClient: client,
        accountId: accountId,
        modelContainer: container,
        outbox: NotebookOutboxDispatcher(
            drain: { await engine.drainPendingWork(userId: accountId) },
            retry: { await engine.retryNotebookWrites(userId: accountId) },
            unsavedCount: { try await engine.notebookUnsavedWriteCount(userId: accountId) },
            retryableCount: { try await engine.notebookRetryableWriteCount(userId: accountId) }
        ),
        isConnected: { connected }
    )
}

// MARK: - Container

private func makeNotebookContainer() throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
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
    private(set) var lastMutationPath: String?
    private(set) var lastMutationMethod: HTTPMethod?
    private(set) var lastMutationQuery: [URLQueryItem] = []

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
        lastMutationPath = endpoint.path
        lastMutationMethod = endpoint.method
        lastMutationQuery = endpoint.query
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
