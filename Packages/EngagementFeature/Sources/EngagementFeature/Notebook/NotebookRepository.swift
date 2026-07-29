import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "notebook")

// MARK: - Pending mutation types

/// Kinds of notebook mutations queued for offline sync.
enum PendingMutationKind: String, Codable {
    case editEntry
    case deleteEntry
    case savedToggle
}

/// A notebook mutation queued while offline. Stored as JSON in CachedKeyValue.
///
/// `attemptCount` / `lastFailureCode` are optional so rows written by an earlier
/// build decode unchanged (a missing key reads as `nil`, never a decode failure
/// that would drop the user's queued text).
struct PendingNotebookMutation: Codable, Sendable, Identifiable {
    let id: String
    let kind: PendingMutationKind
    let entryId: String?
    let bookId: String?
    let updateContent: String?
    let updateTags: [String]?
    let savedValue: Bool?
    let createdAt: Date
    var attemptCount: Int?
    var lastFailureCode: String?

    /// Attempts after which the row stops being retried. It is still RETAINED and
    /// counted — held, never deleted, mirroring the SyncEngine terminal policy.
    static let retryCeiling = 5

    var attempts: Int { attemptCount ?? 0 }
    var isBlocked: Bool { attempts >= Self.retryCeiling }

    func recordingFailure(_ code: String) -> PendingNotebookMutation {
        var copy = self
        copy.attemptCount = attempts + 1
        copy.lastFailureCode = code
        return copy
    }
}

// MARK: - Cache keys

/// Every durable notebook key is account-scoped. A cache row written for account
/// A is unreachable from account B's namespace, so a sign-out/sign-in can never
/// show one reader another reader's notes (CF-023).
private enum NotebookCacheKey {
    static func entries(_ accountId: String) -> String { "notebook.entries.\(accountId)" }
    static func savedBookIds(_ accountId: String) -> String { "notebook.savedBookIds.\(accountId)" }
    static func pendingMutations(_ accountId: String) -> String {
        "notebook.pendingMutations.\(accountId)"
    }
}

/// Closed, privacy-safe failure codes recorded against a retained mutation.
/// User content, tokens, and server messages never enter this string.
private func notebookFailureCode(for error: Error) -> String {
    guard let appError = error as? AppError else { return "notebook.failure.unknown" }
    switch appError {
    case .offline: return "notebook.failure.offline"
    case .unauthenticated, .reauthRequired: return "notebook.failure.authentication"
    case .forbidden: return "notebook.failure.forbidden"
    case .notFound: return "notebook.failure.not_found"
    case .rateLimited: return "notebook.failure.rate_limited"
    case .invalidInput: return "notebook.failure.invalid_input"
    case .server: return "notebook.failure.server"
    case .decoding: return "notebook.failure.response_decoding"
    case .verifierUnavailable: return "notebook.failure.verifier_unavailable"
    }
}

// MARK: - NotebookRepository

/// The data layer for the Notebook + Saved hub (P5.8).
///
/// Reads `GET /book/me/notebook` and `GET /book/me/saved`; writes
/// edits/deletes/saved-toggles online; queues them offline via a lightweight
/// JSON outbox stored in `CachedKeyValue` and drains on reconnect.
public actor NotebookRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    private let modelContainer: ModelContainer?
    /// The account this repository speaks for. Non-optional by construction: there
    /// is no "no account" notebook, and every durable key is derived from it.
    private let accountId: String

    // MARK: In-memory cache

    private struct MemEntry<T: Sendable> {
        let value: T
        let storedAt: Date
        func isStale(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(storedAt) >= ttl
        }
    }

    private var memEntries: MemEntry<[NotebookEntry]>?
    private var memSavedIds: MemEntry<[String]>?
    private let entriesTTL: TimeInterval = 3 * 60
    private let savedTTL: TimeInterval = 5 * 60

    // MARK: Init

    public init(
        apiClient: some APIClientProtocol,
        accountId: String,
        modelContainer: ModelContainer? = nil
    ) {
        self.apiClient = apiClient
        self.accountId = accountId
        self.modelContainer = modelContainer
    }

    // MARK: - Fetch notebook entries

    public func fetchEntries(forceRefresh: Bool = false) async throws -> [NotebookEntry] {
        if !forceRefresh, let entry = memEntries, !entry.isStale(ttl: entriesTTL) {
            return entry.value
        }
        do {
            let resp: NotebookResponse = try await apiClient.send(Endpoints.getNotebook())
            let entries = resp.entries
            memEntries = MemEntry(value: entries, storedAt: Date())
            persistEntriesOnDisk(entries)
            return entries
        } catch AppError.offline {
            if let cached = loadEntriesFromDisk() {
                memEntries = MemEntry(value: cached, storedAt: Date())
                return cached
            }
            if let entry = memEntries { return entry.value }
            throw AppError.offline
        }
    }

    // MARK: - Fetch saved book IDs

    public func fetchSavedBookIds(forceRefresh: Bool = false) async throws -> [String] {
        if !forceRefresh, let entry = memSavedIds, !entry.isStale(ttl: savedTTL) {
            return entry.value
        }
        do {
            let resp: SavedBooksResponse = try await apiClient.send(Endpoints.getSavedBooks())
            let ids = resp.savedBookIds
            memSavedIds = MemEntry(value: ids, storedAt: Date())
            persistSavedIdsOnDisk(ids)
            return ids
        } catch AppError.offline {
            if let cached = loadSavedIdsFromDisk() {
                memSavedIds = MemEntry(value: cached, storedAt: Date())
                return cached
            }
            if let entry = memSavedIds { return entry.value }
            throw AppError.offline
        }
    }

    // MARK: - Edit entry

    /// Edit an entry's content and/or tags.
    ///
    /// Online: PATCH immediately and refresh the in-memory entry.
    /// Any failure — offline OR a server refusal — first makes the typed text
    /// durable in the outbox, then reports the failure. Losing what the reader
    /// typed is the worst thing this feature can do, so the text is written down
    /// before the error is raised, and the entry stays in ``unsyncedEntryIds``
    /// until a server response confirms it. A queued edit is shown, never claimed
    /// as saved.
    @discardableResult
    public func editEntry(
        entryId: String,
        content: String?,
        tags: [String]?
    ) async throws -> NotebookEntry {
        let body = NotebookUpdateRequest(content: content, tags: tags)
        do {
            let endpoint = try Endpoints.patchNotebookEntry(entryId: entryId, body: body)
            let _: NotebookUpdateResponse = try await apiClient.send(endpoint)
            // Refresh full list to get updated entry
            let updated = try await fetchEntries(forceRefresh: true)
            return updated.first { $0.entryId == entryId } ?? makeOptimisticEntry(
                entryId: entryId, content: content, tags: tags
            )
        } catch {
            enqueueEdit(entryId: entryId, content: content, tags: tags)
            let patched = applyOptimisticEdit(entryId: entryId, content: content, tags: tags)
            if case AppError.offline = error { return patched }
            // The write did not land and the app cannot say when it will. Surface
            // the failure so the caller can render the designed error treatment;
            // the text above is already durable and will be replayed.
            throw error
        }
    }

    // MARK: - Delete entry

    /// Delete an entry.
    ///
    /// A confirmed delete removes the entry from the cache. A failed delete keeps
    /// the entry visible — an unconfirmed delete is unknown, not done — while the
    /// intent is retained in the outbox and the failure is surfaced.
    public func deleteEntry(entryId: String) async throws {
        do {
            let _: NotebookDeleteResponse = try await apiClient.send(
                Endpoints.deleteNotebookEntry(entryId: entryId)
            )
            removeEntryFromCache(entryId: entryId)
        } catch {
            enqueueDelete(entryId: entryId)
            if case AppError.offline = error {
                removeEntryFromCache(entryId: entryId)
                return
            }
            throw error
        }
    }

    // MARK: - Toggle saved

    @discardableResult
    public func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
        do {
            let endpoint = try Endpoints.toggleSaved(bookId: bookId, saved: saved)
            let resp: SavedBooksResponse = try await apiClient.send(endpoint)
            let ids = resp.savedBookIds
            memSavedIds = MemEntry(value: ids, storedAt: Date())
            persistSavedIdsOnDisk(ids)
            return ids
        } catch AppError.offline {
            enqueueSavedToggle(bookId: bookId, saved: saved)
            let optimistic = applySavedToggle(bookId: bookId, saved: saved)
            return optimistic
        }
    }

    // MARK: - Drain pending mutations

    /// Replay queued offline mutations against the API. Call when connectivity returns.
    ///
    /// **Only a server-confirmed apply removes a row.** Every failure class —
    /// offline, 404, 5xx, decode — retains the user's queued write with an
    /// incremented attempt count and a privacy-safe failure code. A row that has
    /// crossed ``PendingNotebookMutation/retryCeiling`` stops being retried but is
    /// still held and counted (``blockedMutationCount``), never deleted.
    public func drainPendingMutations() async {
        let mutations = loadPendingMutations()
        guard !mutations.isEmpty else { return }
        var retained: [PendingNotebookMutation] = []
        var appliedCount = 0
        for mutation in mutations {
            guard !mutation.isBlocked else {
                // Held, not retried, not lost.
                retained.append(mutation)
                continue
            }
            do {
                try await replay(mutation)
                appliedCount += 1
            } catch {
                let code = notebookFailureCode(for: error)
                log.warning("Notebook mutation drain failed: \(code, privacy: .public)")
                retained.append(mutation.recordingFailure(code))
            }
        }
        savePendingMutations(retained)
        // Only refresh when the server actually accepted something.
        if appliedCount > 0 {
            _ = try? await fetchEntries(forceRefresh: true)
            _ = try? await fetchSavedBookIds(forceRefresh: true)
        }
    }

    /// Sends one queued mutation. A row that cannot be addressed (no entry/book
    /// identity) is undispatchable rather than applied — it throws so the caller
    /// retains it instead of dropping it.
    private func replay(_ mutation: PendingNotebookMutation) async throws {
        switch mutation.kind {
        case .editEntry:
            guard let entryId = mutation.entryId else { throw AppError.invalidInput("notebook.mutation.unaddressable") }
            let body = NotebookUpdateRequest(
                content: mutation.updateContent,
                tags: mutation.updateTags
            )
            let endpoint = try Endpoints.patchNotebookEntry(entryId: entryId, body: body)
            let _: NotebookUpdateResponse = try await apiClient.send(endpoint)
        case .deleteEntry:
            guard let entryId = mutation.entryId else { throw AppError.invalidInput("notebook.mutation.unaddressable") }
            let _: NotebookDeleteResponse = try await apiClient.send(
                Endpoints.deleteNotebookEntry(entryId: entryId)
            )
        case .savedToggle:
            guard let bookId = mutation.bookId,
                  let saved = mutation.savedValue else { throw AppError.invalidInput("notebook.mutation.unaddressable") }
            let endpoint = try Endpoints.toggleSaved(bookId: bookId, saved: saved)
            let _: SavedBooksResponse = try await apiClient.send(endpoint)
        }
    }

    // MARK: - Cache invalidation

    public func invalidateAll() {
        memEntries = nil
        memSavedIds = nil
    }

    // MARK: - Pending mutations count

    public var pendingMutationCount: Int {
        loadPendingMutations().count
    }

    /// Rows that stopped being retried but are still held. A non-zero count means
    /// writes are stuck, not gone — the UI must be able to say so.
    public var blockedMutationCount: Int {
        loadPendingMutations().filter(\.isBlocked).count
    }

    /// Entries carrying an unconfirmed edit or delete. Anything in this set is
    /// displayed as pending; it must never be presented as saved.
    public var unsyncedEntryIds: Set<String> {
        Set(loadPendingMutations().compactMap { $0.kind == .savedToggle ? nil : $0.entryId })
    }

    /// The text still queued for an entry, if any.
    ///
    /// The editor reads this so a reader whose write failed is shown their own
    /// words back — marked unsaved — instead of the server's older copy.
    public func queuedEditContent(forEntryId entryId: String) -> String? {
        loadPendingMutations()
            .last { $0.kind == .editEntry && $0.entryId == entryId }?
            .updateContent
    }

    // MARK: - Private helpers

    private func removeEntryFromCache(entryId: String) {
        if var entries = memEntries?.value {
            entries.removeAll { $0.entryId == entryId }
            memEntries = MemEntry(value: entries, storedAt: Date())
            persistEntriesOnDisk(entries)
        }
    }

    private func applyOptimisticEdit(
        entryId: String,
        content: String?,
        tags: [String]?
    ) -> NotebookEntry {
        guard var entries = memEntries?.value,
              let idx = entries.firstIndex(where: { $0.entryId == entryId }) else {
            return makeOptimisticEntry(entryId: entryId, content: content, tags: tags)
        }
        let old = entries[idx]
        let patched = NotebookEntry(
            entryId: old.entryId,
            bookId: old.bookId,
            chapterId: old.chapterId,
            type: old.type,
            content: content ?? old.content,
            quote: old.quote,
            createdAt: old.createdAt,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            bookTitle: old.bookTitle,
            chapterTitle: old.chapterTitle,
            chapterNumber: old.chapterNumber,
            tags: tags ?? old.tags
        )
        entries[idx] = patched
        memEntries = MemEntry(value: entries, storedAt: Date())
        persistEntriesOnDisk(entries)
        return patched
    }

    private func makeOptimisticEntry(
        entryId: String,
        content: String?,
        tags: [String]?
    ) -> NotebookEntry {
        NotebookEntry(
            entryId: entryId,
            bookId: "",
            chapterId: nil,
            type: .note,
            content: content,
            quote: nil,
            createdAt: ISO8601DateFormatter().string(from: Date()),
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            bookTitle: nil,
            chapterTitle: nil,
            chapterNumber: nil,
            tags: tags
        )
    }

    private func applySavedToggle(bookId: String, saved: Bool) -> [String] {
        var ids = memSavedIds?.value ?? []
        if saved {
            if !ids.contains(bookId) { ids.append(bookId) }
        } else {
            ids.removeAll { $0 == bookId }
        }
        memSavedIds = MemEntry(value: ids, storedAt: Date())
        persistSavedIdsOnDisk(ids)
        return ids
    }

    // MARK: - Outbox helpers

    private func enqueueEdit(entryId: String, content: String?, tags: [String]?) {
        var mutations = loadPendingMutations()
        // Replace earlier edit for same entry
        mutations.removeAll { $0.kind == .editEntry && $0.entryId == entryId }
        mutations.append(PendingNotebookMutation(
            id: UUID().uuidString,
            kind: .editEntry,
            entryId: entryId,
            bookId: nil,
            updateContent: content,
            updateTags: tags,
            savedValue: nil,
            createdAt: Date()
        ))
        savePendingMutations(mutations)
    }

    private func enqueueDelete(entryId: String) {
        var mutations = loadPendingMutations()
        // A delete supersedes any queued edits for this entry
        mutations.removeAll { $0.entryId == entryId }
        mutations.append(PendingNotebookMutation(
            id: UUID().uuidString,
            kind: .deleteEntry,
            entryId: entryId,
            bookId: nil,
            updateContent: nil,
            updateTags: nil,
            savedValue: nil,
            createdAt: Date()
        ))
        savePendingMutations(mutations)
    }

    private func enqueueSavedToggle(bookId: String, saved: Bool) {
        var mutations = loadPendingMutations()
        // Replace earlier toggle for same book
        mutations.removeAll { $0.kind == .savedToggle && $0.bookId == bookId }
        mutations.append(PendingNotebookMutation(
            id: UUID().uuidString,
            kind: .savedToggle,
            entryId: nil,
            bookId: bookId,
            updateContent: nil,
            updateTags: nil,
            savedValue: saved,
            createdAt: Date()
        ))
        savePendingMutations(mutations)
    }

    private func loadPendingMutations() -> [PendingNotebookMutation] {
        guard let container = modelContainer else { return [] }
        let context = ModelContext(container)
        let key = NotebookCacheKey.pendingMutations(accountId)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first,
              let data = entry.value.data(using: .utf8) else { return [] }
        return (try? JSONCoding.decoder.decode([PendingNotebookMutation].self, from: data)) ?? []
    }

    private func savePendingMutations(_ mutations: [PendingNotebookMutation]) {
        guard let container = modelContainer else { return }
        guard let data = try? JSONCoding.encoder.encode(mutations),
              let json = String(data: data, encoding: .utf8) else { return }
        writeCachedKeyValue(key: NotebookCacheKey.pendingMutations(accountId), value: json, container: container)
    }

    // MARK: - Disk cache

    private func persistEntriesOnDisk(_ entries: [NotebookEntry]) {
        guard let container = modelContainer else { return }
        // We cannot encode NotebookResponse directly (no init), so wrap manually
        struct Wrapper: Encodable { let entries: [NotebookEntry] }
        guard let data = try? JSONCoding.encoder.encode(Wrapper(entries: entries)),
              let json = String(data: data, encoding: .utf8) else { return }
        writeCachedKeyValue(key: NotebookCacheKey.entries(accountId), value: json, container: container)
    }

    private func loadEntriesFromDisk() -> [NotebookEntry]? {
        guard let container = modelContainer else { return nil }
        let context = ModelContext(container)
        let key = NotebookCacheKey.entries(accountId)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first,
              let data = entry.value.data(using: .utf8) else { return nil }
        struct Wrapper: Decodable { let entries: [NotebookEntry] }
        return (try? JSONCoding.decoder.decode(Wrapper.self, from: data))?.entries
    }

    private func persistSavedIdsOnDisk(_ ids: [String]) {
        guard let container = modelContainer else { return }
        guard let data = try? JSONCoding.encoder.encode(ids),
              let json = String(data: data, encoding: .utf8) else { return }
        writeCachedKeyValue(key: NotebookCacheKey.savedBookIds(accountId), value: json, container: container)
    }

    private func loadSavedIdsFromDisk() -> [String]? {
        guard let container = modelContainer else { return nil }
        let context = ModelContext(container)
        let key = NotebookCacheKey.savedBookIds(accountId)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first,
              let data = entry.value.data(using: .utf8) else { return nil }
        return try? JSONCoding.decoder.decode([String].self, from: data)
    }

    private func writeCachedKeyValue(key: String, value: String, container: ModelContainer) {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        if let existing = (try? context.fetch(descriptor))?.first {
            existing.value = value
            existing.updatedAt = Date()
        } else {
            context.insert(CachedKeyValue(key: key, value: value))
        }
        do {
            try context.save()
        } catch {
            log.warning("Notebook cache write failed for '\(key)': \(error)")
        }
    }
}
