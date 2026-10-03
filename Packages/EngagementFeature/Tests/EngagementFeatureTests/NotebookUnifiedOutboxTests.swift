import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import EngagementFeature

/// W3-NOTEBOOK (CL-075, CR2-persistence-schema-and-data-actors-03) — one outbox.
///
/// Every notebook-family write lives in `PendingMutation`, SyncEngine is its only
/// dispatcher, and the Notebook banner renders ONE count: SyncEngine's
/// quarantined-plus-failed notebook-family rows for this account (highlight
/// creates, AI notes and capture uploads included). The repository's private
/// `CachedKeyValue` queue is gone; its rows are migrated once, with read-back.
///
/// Wire shapes are the W1-BE-NOTEBOOK contract (BACKEND e37a8b2,
/// `app/app/api/book/_contracts/native-contract-registry.ts` `notebook.patch`
/// `{ id, content, tags }` → `{ entry }`, `notebook.delete` → `{ deleted: true }`).
@Suite("Notebook unified outbox", .serialized)
struct NotebookUnifiedOutboxTests {

    static let account = "account-a"
    static let noteId = "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a"
    static let highlightId = "highlight:9b2e4c1a-0d3f-4a5b-8c6d-7e8f9a0b1c2d"

    // MARK: J — one count

    @Test("a quarantined highlight create, a quarantined AI note and a failed note edit for the same account give blockedMutationCount 3; another account's rows are not counted")
    @MainActor
    func oneCountCoversEveryNotebookFamilyRow() async throws {
        let container = try Self.container()
        let server = Server(entries: Self.entries)
        let (repo, _) = Self.journaledRepo(server, container: container, connected: true)
        let context = ModelContext(container)
        // A reader highlight create held for want of a chapter number, and an
        // Ask note held after the retry ceiling: rows the old banner never saw.
        context.insert(try Self.row(.highlightWrite, Self.highlightCreate, held: "sync.quarantine.unrepresentable_on_deployed_contract"))
        context.insert(try Self.row(.notebookWrite, Self.aiNote, held: "sync.quarantine.terminal_retry_exhausted"))
        // Another account's held rows: never this account's count.
        context.insert(try Self.row(.notebookWrite, Self.aiNote, held: "sync.quarantine.terminal_retry_exhausted", userId: "account-b"))
        context.insert(try Self.row(.highlightWrite, Self.highlightCreate, held: "sync.quarantine.unrepresentable_on_deployed_contract", userId: "account-b"))
        try context.save()
        // A Notebook-screen edit the server refuses: a failed row.
        await server.failMutations(with: .notFound)

        let model = NotebookModel(repository: repo)
        await model.load().value
        await model.saveEdit(entryId: Self.noteId, content: "Make the cue obvious and easy.", tags: [])

        #expect(model.blockedMutationCount == 3)
        #expect(model.mutationNotice == .writeFailed)
        #expect(model.isUnsynced(Self.noteId))
    }

    @Test("a measurement taken across a session boundary is published nowhere")
    @MainActor
    func countIsRevalidatedBeforePublish() async throws {
        let container = try Self.container()
        let context = ModelContext(container)
        context.insert(try Self.row(.notebookWrite, Self.aiNote, held: "sync.quarantine.terminal_retry_exhausted"))
        try context.save()
        let engine = SyncEngine(apiClient: Server(entries: []), container: container)
        let permit = SessionWorkPermit()
        let account = Self.account
        // The account signs out while its count is being measured.
        let repo = NotebookRepository(
            apiClient: Server(entries: Self.entries),
            accountId: account,
            modelContainer: container,
            outbox: NotebookOutboxDispatcher(
                drain: { await engine.drainPendingWork(userId: account) },
                retry: { await engine.retryNotebookWrites(userId: account) },
                unsavedCount: {
                    let count = try await engine.notebookUnsavedWriteCount(userId: account)
                    permit.invalidate()
                    return count
                },
                retryableCount: { try await engine.notebookRetryableWriteCount(userId: account) }
            ),
            workPermit: permit
        )
        #expect(await repo.unsavedWrites() == nil)

        let model = NotebookModel(repository: repo)
        await model.load().value
        #expect(model.blockedMutationCount == 0)
    }

    // MARK: K — no second queue

    @Test("an edit and a delete from the Notebook are PendingMutation rows; legacy notebook.pendingMutations rows are migrated once with read-back and the key removed only after")
    func notebookWritesAreJournaledAndLegacyRowsMigrateOnce() async throws {
        let container = try Self.container()
        let legacy = [
            PendingNotebookMutation(id: "l-1", kind: .editEntry, entryId: Self.noteId, bookId: nil,
                                    updateContent: "typed on the old build", updateTags: ["habits"], savedValue: nil,
                                    createdAt: Date(timeIntervalSince1970: 1_000),
                                    attemptCount: PendingNotebookMutation.retryCeiling,
                                    lastFailureCode: NotebookFailureCode.unrepresentable),
            PendingNotebookMutation(id: "l-2", kind: .editEntry, entryId: "note:atomic-habits:3", bookId: nil,
                                    updateContent: "a derived note", updateTags: nil, savedValue: nil,
                                    createdAt: Date(timeIntervalSince1970: 1_001),
                                    attemptCount: PendingNotebookMutation.retryCeiling,
                                    lastFailureCode: NotebookFailureCode.legacyRouteUnavailable),
            PendingNotebookMutation(id: "l-3", kind: .deleteEntry, entryId: Self.highlightId, bookId: nil,
                                    updateContent: nil, updateTags: nil, savedValue: nil,
                                    createdAt: Date(timeIntervalSince1970: 1_002), attemptCount: 2,
                                    lastFailureCode: "notebook.failure.offline"),
            PendingNotebookMutation(id: "l-4", kind: .savedToggle, entryId: nil, bookId: "deep-work",
                                    updateContent: nil, updateTags: nil, savedValue: true,
                                    createdAt: Date(timeIntervalSince1970: 1_003),
                                    attemptCount: PendingNotebookMutation.retryCeiling,
                                    lastFailureCode: "notebook.failure.server"),
        ]
        try Self.seedLegacy(legacy, in: container)
        // A crash after an earlier run journaled l-1 but before it removed the
        // key: the rerun must not journal l-1 twice, and its read-back must
        // accept the row an earlier encode wrote (JSON key order is not stable
        // across encodes, so these keys are deliberately in another order).
        let earlier = PendingMutation(
            mutationId: NotebookLegacyQueue.mutationId(accountId: Self.account, legacyId: "l-1"),
            userId: Self.account, kindRaw: "notebookWrite",
            payloadJSON: #"{"tags":["habits"],"type":"note","content":"typed on the old build","chapterId":"","bookId":"","entryId":"\#(Self.noteId)"}"#,
            createdAt: Date(timeIntervalSince1970: 1_000)
        )
        let seed = ModelContext(container)
        seed.insert(earlier)
        try seed.save()

        let server = Server(entries: Self.entries)
        let (repo, engine) = Self.journaledRepo(server, container: container, connected: false)

        #expect(repo.legacyQueueState == .migrated(4))
        #expect(try Self.legacyBlob(in: container) == nil)
        let migrated = try Self.rows(in: container)
        #expect(migrated.count == 4)
        let byId = Dictionary(uniqueKeysWithValues: migrated.map { ($0.mutationId, $0) })
        let id = { NotebookLegacyQueue.mutationId(accountId: Self.account, legacyId: $0) }
        // First-class: the W1 contract can now express it, so it is released.
        #expect(byId[id("l-1")]?.statusRaw == "pending")
        // Derived: still parked.
        #expect(byId[id("l-2")]?.statusRaw == "quarantined")
        #expect(byId[id("l-2")]?.lastError == "sync.quarantine.unrepresentable_on_deployed_contract")
        #expect(byId[id("l-3")]?.statusRaw == "pending")
        // Parked by transient failures: held at the ceiling, where Try Again reaches it.
        #expect(byId[id("l-4")]?.lastError == "sync.quarantine.terminal_retry_exhausted")
        // The saved toggle is the row SyncEngine dispatches.
        let toggle = try #require(byId[id("l-4")]).payloadJSON
        let decoded = try JSONDecoder().decode(SavedTogglePayload.self, from: Data(toggle.utf8))
        #expect(decoded.bookId == "deep-work" && decoded.saved)

        // Once: a second build of the repository finds nothing to migrate.
        let again = NotebookRepository(apiClient: server, accountId: Self.account, modelContainer: container)
        #expect(again.legacyQueueState == .absent)
        #expect(try Self.rows(in: container).count == 4)

        // The migrated rows drain through the engine: the edit as PATCH
        // { id, content, tags }, the delete by the highlight's bare id; the
        // derived edit is never sent.
        await engine.drainPendingWork(userId: Self.account)
        let sent = await server.mutations()
        #expect(sent.filter { $0.method == .patch }.compactMap(\.body) == [
            ["id": Self.noteId, "content": "typed on the old build", "tags": ["habits"]] as NSDictionary,
        ])
        #expect(sent.filter { $0.method == .delete }.map(\.query) == [
            [URLQueryItem(name: "id", value: "9b2e4c1a-0d3f-4a5b-8c6d-7e8f9a0b1c2d")],
        ])
        _ = repo
    }

    @Test("a Notebook edit, delete and saved toggle land as PendingMutation rows, never in a CachedKeyValue queue")
    func notebookWritesGoToTheSharedJournal() async throws {
        let container = try Self.container()
        let server = Server(entries: Self.entries)
        let (repo, _) = Self.journaledRepo(server, container: container, connected: false)
        _ = try await repo.fetchEntries()

        let edit = try await repo.editEntry(entryId: Self.noteId, content: "Make the cue obvious and easy.", tags: ["habits"])
        let delete = try await repo.deleteEntry(entryId: Self.highlightId)
        let toggled = try await repo.toggleSaved(bookId: "deep-work", saved: true)

        guard case .queued = edit else {
            Issue.record("an edit with no path is queued, not confirmed")
            return
        }
        #expect(delete == .queued)
        #expect(toggled.contains("deep-work"))
        let rows = try Self.rows(in: container)
        #expect(rows.map(\.kindRaw) == ["notebookWrite", "notebookDelete", "savedToggle"])
        #expect(rows.allSatisfy { $0.userId == Self.account && $0.statusRaw == "pending" })
        let editPayload = try rows[0].decodePayload(as: NotebookWritePayload.self)
        #expect(editPayload.entryId == Self.noteId)
        #expect(editPayload.content == "Make the cue obvious and easy.")
        #expect(editPayload.tags == ["habits"])
        #expect(try rows[1].decodePayload(as: NotebookDeletePayload.self) == NotebookDeletePayload(serverEntryId: Self.highlightId))
        let toggle = try JSONDecoder().decode(SavedTogglePayload.self, from: Data(rows[2].payloadJSON.utf8))
        #expect(toggle.bookId == "deep-work" && toggle.saved)
        #expect(try Self.legacyBlob(in: container) == nil)
        #expect(await server.mutations().isEmpty)
    }

    @Test("a first-class note:<uuid> edit is sent once as PATCH { id, content, tags } and shown only once confirmed")
    @MainActor
    func firstClassEditIsSentAndConfirmed() async throws {
        let container = try Self.container()
        let server = Server(entries: Self.entries)
        let (repo, _) = Self.journaledRepo(server, container: container, connected: true)
        let model = NotebookModel(repository: repo)
        await model.load().value

        await model.saveEdit(entryId: Self.noteId, content: "Make the cue obvious and easy.", tags: ["habits"])

        let sent = await server.mutations()
        #expect(sent.count == 1)
        #expect(sent.first?.body == ["id": Self.noteId, "content": "Make the cue obvious and easy.", "tags": ["habits"]] as NSDictionary)
        #expect(sent.first?.idempotencyKey != nil)
        #expect(model.mutationNotice == nil)
        #expect(!model.isUnsynced(Self.noteId))
        #expect(model.allEntries.first { $0.entryId == Self.noteId }?.content == "Make the cue obvious and easy.")
        #expect(try Self.rows(in: container).isEmpty)
    }
}

// MARK: - Shared support (nested, so the merged test module has no top-level helper)

extension NotebookUnifiedOutboxTests {

    static let entries: [NotebookEntry] = [
        NotebookEntry(entryId: noteId, bookId: "atomic-habits", chapterId: nil, type: .note,
                      content: "Make the cue obvious.", quote: nil,
                      createdAt: "2026-10-01T12:00:00.000Z", updatedAt: "2026-10-01T12:00:00.000Z",
                      bookTitle: "Atomic Habits", chapterTitle: "The Habit Loop", chapterNumber: 3,
                      tags: ["ai-answer"], mutable: true),
        NotebookEntry(entryId: highlightId, bookId: "deep-work", chapterId: nil, type: .highlight,
                      content: "Deep work is rare.", quote: "Deep work is rare.",
                      createdAt: "2026-09-30T08:00:00.000Z", updatedAt: "2026-09-30T08:00:00.000Z",
                      bookTitle: "Deep Work", chapterTitle: "Rare", chapterNumber: 2, tags: [], mutable: true),
    ]

    static let highlightCreate = HighlightWritePayload(
        localAnnotationId: "local-1", bookId: "atomic-habits", chapterId: "ch-uncached",
        variantKey: "standard", toneKey: "direct", blockIndex: 0, blockType: "paragraph",
        startChar: 0, endChar: 4, snippet: "cue", color: "yellow"
    )

    static let aiNote = NotebookWritePayload(
        bookId: "atomic-habits", chapterId: "", type: "note", content: "Q / A",
        tags: ["ai-answer"], isBookLevel: true
    )

    static func container() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV8.models)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelStoreOpener.open(for: schema, configurations: configuration)
    }

    /// The production composition (`NotebookOutboxDispatcher.syncEngine`), over a
    /// scripted server: a repository that journals, and the engine that sends.
    static func journaledRepo(
        _ server: Server,
        container: ModelContainer,
        connected: Bool,
        accountId: String = account
    ) -> (NotebookRepository, SyncEngine) {
        let engine = SyncEngine(apiClient: server, container: container)
        let repo = NotebookRepository(
            apiClient: server,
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
        return (repo, engine)
    }

    static func row<P: Encodable>(
        _ kind: MutationKind, _ payload: P, held code: String, userId: String = account
    ) throws -> PendingMutation {
        let row = try PendingMutation.make(userId: userId, kind: kind, payload: payload)
        row.statusRaw = "quarantined"
        row.lastError = code
        return row
    }

    static func rows(in container: ModelContainer) throws -> [PendingMutation] {
        try ModelContext(container).fetch(FetchDescriptor<PendingMutation>(sortBy: [SortDescriptor(\.createdAt)]))
    }

    static func seedLegacy(_ rows: [PendingNotebookMutation], in container: ModelContainer) throws {
        let json = try #require(String(data: try JSONCoding.encoder.encode(rows), encoding: .utf8))
        try seedLegacyBlob(json, in: container)
    }

    static func seedLegacyBlob(_ value: String, in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.insert(CachedKeyValue(key: "notebook.pendingMutations.\(account)", value: value))
        try context.save()
    }

    static func legacyBlob(in container: ModelContainer) throws -> String? {
        let key = "notebook.pendingMutations.\(account)"
        let descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
        return try ModelContext(container).fetch(descriptor).first?.value
    }

    /// One request the server received.
    struct Request: Sendable {
        let method: HTTPMethod
        let path: String
        let query: [URLQueryItem]
        let bodyData: Data?
        let idempotencyKey: String?

        var body: NSDictionary? {
            bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? NSDictionary }
        }
    }

    /// `/book/me/notebook` and `/book/me/saved` in the W1 shapes: GET pages of
    /// `pageSize` with `{ entries, items, totalCount, nextCursor, hasMore }`
    /// (`notebook/route.ts:175-181`), PATCH → `{ entry }`, DELETE →
    /// `{ deleted: true }`. Writes can be failed or held mid-request.
    actor Server: APIClientProtocol {
        private var entries: [NotebookEntry]
        private let pageSize: Int
        private var mutationError: AppError?
        private var failingPage: (index: Int, error: AppError)?
        private var holding = false
        private var heldCount = 0
        private var log: [Request] = []

        init(entries: [NotebookEntry], pageSize: Int = 500) {
            self.entries = entries
            self.pageSize = pageSize
        }

        func failMutations(with error: AppError?) { mutationError = error }
        func failPage(_ index: Int, with error: AppError?) { failingPage = error.map { (index, $0) } }
        func setEntries(_ entries: [NotebookEntry]) { self.entries = entries }
        func hold() { holding = true }
        func release() { holding = false }
        func waitingCount() -> Int { heldCount }
        func mutations() -> [Request] { log.filter { $0.method != .get } }
        func reads() -> [Request] { log.filter { $0.method == .get } }

        func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
            log.append(Request(method: endpoint.method, path: endpoint.path, query: endpoint.query,
                               bodyData: endpoint.httpBody, idempotencyKey: endpoint.idempotencyKey))
            let data: Data
            if endpoint.method == .get {
                data = try page(endpoint)
            } else {
                heldCount += 1
                while holding { try? await Task.sleep(for: .milliseconds(2)) }
                heldCount -= 1
                if let mutationError { throw mutationError }
                data = try mutationResponse(endpoint)
            }
            return try JSONCoding.decoder.decode(T.self, from: data)
        }

        private func page(_ endpoint: Endpoint) throws -> Data {
            if endpoint.path == "/book/me/saved" {
                return try JSONSerialization.data(withJSONObject: ["savedBookIds": ["deep-work"]])
            }
            let offset = endpoint.query.first { $0.name == "cursor" }?.value.flatMap(Int.init) ?? 0
            if let failingPage, failingPage.index == offset / max(pageSize, 1) { throw failingPage.error }
            let slice = Array(entries.dropFirst(offset).prefix(pageSize))
            let next = offset + slice.count
            let hasMore = next < entries.count
            return try JSONCoding.encoder.encode(
                Page(entries: slice, totalCount: entries.count, nextCursor: hasMore ? String(next) : nil, hasMore: hasMore)
            )
        }

        private struct Page: Encodable {
            let entries: [NotebookEntry]
            let totalCount: Int
            let nextCursor: String?
            let hasMore: Bool
        }

        private func mutationResponse(_ endpoint: Endpoint) throws -> Data {
            switch endpoint.method {
            case .delete:
                return try JSONSerialization.data(withJSONObject: ["deleted": true])
            case .post where endpoint.path == "/book/me/saved":
                return try JSONSerialization.data(withJSONObject: ["savedBookIds": ["deep-work"]])
            default:
                let body = endpoint.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                let id = body["id"] as? String ?? body["highlightId"] as? String ?? "unknown"
                return try JSONSerialization.data(withJSONObject: [
                    "entry": ["id": id, "type": "note", "bookId": "atomic-habits", "content": body["content"] ?? ""],
                ])
            }
        }
    }
}
