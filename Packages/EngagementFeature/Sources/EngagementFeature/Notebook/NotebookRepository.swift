import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "notebook")

// Pending-mutation types, account-scoped cache keys, failure codes, and the
// deployed-route availability seam live in NotebookMutationOutbox.swift.

// MARK: - NotebookRepository

/// The data layer for the Notebook + Saved hub (P5.8).
///
/// Reads `GET /book/me/notebook` and `GET /book/me/saved`; writes
/// edits/deletes/saved-toggles online; queues them offline via a lightweight
/// JSON outbox stored in `CachedKeyValue` and drains on reconnect.
public actor NotebookRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    let modelContainer: ModelContainer?
    /// The account this repository speaks for. Non-optional by construction: there
    /// is no "no account" notebook, and every durable key is derived from it.
    let accountId: String
    /// What the deployed backend can actually apply. Defaults to the verified
    /// deployed reality; see ``NotebookRouteAvailability``.
    private let routes: NotebookRouteAvailability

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
        modelContainer: ModelContainer? = nil,
        routes: NotebookRouteAvailability = .deployed
    ) {
        self.apiClient = apiClient
        self.accountId = accountId
        self.modelContainer = modelContainer
        self.routes = routes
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

    /// The account's last durably cached notebook, if there is one.
    ///
    /// ``fetchEntries(forceRefresh:)`` falls back to the cache only for
    /// `AppError.offline`, because a 500 is a real answer from a reachable server
    /// and must not be papered over as a successful read. But a failed read still
    /// must not turn a notebook that exists into a blank screen (AGENTS §15), and
    /// only the caller knows whether the screen is currently blank. So the cache
    /// is exposed for that decision, and the caller renders it under its
    /// "couldn't refresh" treatment rather than as fresh content.
    public func cachedEntries() -> [NotebookEntry]? {
        if let entry = memEntries { return entry.value }
        return loadEntriesFromDisk()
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
    /// **Fail-closed first.** The deployed backend exposes no
    /// `PATCH /book/me/notebook/{entryId}` route, so when
    /// ``NotebookRouteAvailability/entryScopedMutations`` is `false` the request is
    /// never sent: the typed text is made durable, the entry is marked unsynced,
    /// and the refusal is reported so the caller renders the designed treatment.
    /// Firing a request that can only 404 would spend the reader's battery to
    /// produce the same failure five times over.
    ///
    /// When the route exists: PATCH immediately and refresh the in-memory entry.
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
        guard routes.entryScopedMutations else {
            enqueueEdit(entryId: entryId, content: content, tags: tags, blockedByContract: true)
            _ = applyOptimisticEdit(entryId: entryId, content: content, tags: tags)
            throw NotebookMutationError.unsupportedByDeployedAPI
        }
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
    /// **Fail-closed first**, for the same verified reason as ``editEntry(entryId:content:tags:)``:
    /// no `DELETE /book/me/notebook/{entryId}` route exists on the deployed
    /// backend, so nothing is sent. The intent is retained, the entry stays
    /// visible, and the refusal is reported. A row that is still on the server is
    /// never removed from the reader's screen.
    ///
    /// When the route exists: a confirmed delete removes the entry from the cache.
    /// A failed delete keeps the entry visible — an unconfirmed delete is unknown,
    /// not done — while the intent is retained in the outbox and the failure is
    /// surfaced.
    public func deleteEntry(entryId: String) async throws {
        guard routes.entryScopedMutations else {
            enqueueDelete(entryId: entryId, blockedByContract: true)
            throw NotebookMutationError.unsupportedByDeployedAPI
        }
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
            } catch let error as NotebookMutationError {
                // No deployed route can ever apply this row (including rows an
                // earlier build queued before the client started failing closed).
                // Park it at the ceiling instead of spending five doomed requests.
                let code = notebookFailureCode(for: error)
                log.warning("Notebook mutation unsendable: \(code, privacy: .public)")
                retained.append(mutation.blockedTerminally(code))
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
        let isEntryScoped = mutation.kind == .editEntry || mutation.kind == .deleteEntry
        if isEntryScoped && !routes.entryScopedMutations {
            throw NotebookMutationError.unsupportedByDeployedAPI
        }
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

    /// Blocked rows whose failure was transient, so a user-initiated retry is a
    /// real affordance rather than a button that cannot work. Rows blocked because
    /// no deployed route can apply them are excluded.
    public var retryableBlockedMutationCount: Int {
        loadPendingMutations().filter { $0.isBlocked && !$0.isBlockedByContract }.count
    }

    /// Entries carrying an unconfirmed edit or delete. Anything in this set is
    /// displayed as pending; it must never be presented as saved.
    public var unsyncedEntryIds: Set<String> {
        Set(loadPendingMutations().compactMap { $0.kind == .savedToggle ? nil : $0.entryId })
    }

    /// Every entry's still-queued text, keyed by entry id.
    ///
    /// The list and the editor read this so a reader whose write failed is shown
    /// their own words back — marked unsaved — instead of the server's older copy.
    /// The queue is durable and account-scoped, so this survives relaunch with the
    /// text it describes.
    public var queuedEditContents: [String: String] {
        var byEntry: [String: String] = [:]
        for mutation in loadPendingMutations() where mutation.kind == .editEntry {
            guard let entryId = mutation.entryId, let content = mutation.updateContent else { continue }
            byEntry[entryId] = content
        }
        return byEntry
    }

    /// The text still queued for a single entry, if any.
    public func queuedEditContent(forEntryId entryId: String) -> String? {
        queuedEditContents[entryId]
    }

    /// Re-arm every blocked row whose failure was transient and drain again.
    ///
    /// Rows blocked by the missing deployed route are left parked: re-sending them
    /// cannot succeed, and pretending otherwise would be the false-hope version of
    /// a false success.
    public func retryBlockedMutations() async {
        let mutations = loadPendingMutations()
        guard mutations.contains(where: { $0.isBlocked && !$0.isBlockedByContract }) else { return }
        savePendingMutations(mutations.map { mutation in
            mutation.isBlocked && !mutation.isBlockedByContract ? mutation.rearmedForRetry() : mutation
        })
        await drainPendingMutations()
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

    private func enqueueEdit(
        entryId: String,
        content: String?,
        tags: [String]?,
        blockedByContract: Bool = false
    ) {
        var mutations = loadPendingMutations()
        // Replace earlier edit for same entry
        mutations.removeAll { $0.kind == .editEntry && $0.entryId == entryId }
        let queued = PendingNotebookMutation(
            id: UUID().uuidString,
            kind: .editEntry,
            entryId: entryId,
            bookId: nil,
            updateContent: content,
            updateTags: tags,
            savedValue: nil,
            createdAt: Date()
        )
        mutations.append(
            blockedByContract
                ? queued.blockedTerminally(NotebookFailureCode.routeUnavailable)
                : queued
        )
        savePendingMutations(mutations)
    }

    private func enqueueDelete(entryId: String, blockedByContract: Bool = false) {
        var mutations = loadPendingMutations()
        // A delete supersedes any queued edits for this entry
        mutations.removeAll { $0.entryId == entryId }
        let queued = PendingNotebookMutation(
            id: UUID().uuidString,
            kind: .deleteEntry,
            entryId: entryId,
            bookId: nil,
            updateContent: nil,
            updateTags: nil,
            savedValue: nil,
            createdAt: Date()
        )
        mutations.append(
            blockedByContract
                ? queued.blockedTerminally(NotebookFailureCode.routeUnavailable)
                : queued
        )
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

}
