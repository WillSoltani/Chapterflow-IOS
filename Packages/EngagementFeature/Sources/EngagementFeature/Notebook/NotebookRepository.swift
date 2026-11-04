import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "notebook")

// What the W1 collection route serves (`app/app/api/book/me/notebook/route.ts`,
// BACKEND e37a8b2): GET (paged, `?cursor=`), POST, PATCH `{ id, content, tags }`
// for a first-class `note:<uuid>`, and DELETE `?id=` for a highlight or a
// first-class entry. Derived entries are read-only. The journal, the legacy
// migration and the hand-off types live in NotebookMutationOutbox.swift.

// MARK: - NotebookRepository

/// The data layer for the Notebook (P5.8).
///
/// Reads `GET /book/me/notebook` (every page) and `GET /book/me/saved`.
///
/// ### One outbox, one dispatcher (CL-075)
///
/// Every durable write it makes — a note edit, an entry delete, a saved toggle —
/// is a `PendingMutation` row in the account's shared journal, the same journal
/// the reader's highlight creates, Ask saves and capture uploads use. This
/// repository journals and hands off; `SyncEngine` is the only dispatcher
/// (``NotebookOutboxDispatcher``). It owns no second queue: the retired
/// `CachedKeyValue` queue is migrated into the journal once, when the repository
/// is built at session start (``legacyQueueState``).
///
/// Because the engine drains on reconnect, foreground and session start, a
/// write queued offline is sent with no Notebook screen alive.
///
/// With no durable store (previews and unit tests) a write cannot be journaled,
/// so it is sent directly and its failure is thrown: nothing is ever reported as
/// queued that was not written down.
public actor NotebookRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    let modelContainer: ModelContainer?
    /// The account this repository speaks for. Non-optional by construction: there
    /// is no "no account" notebook, and every durable key is derived from it.
    let accountId: String
    private let outbox: NotebookOutboxDispatcher?
    private let workPermit: SessionWorkPermit
    private let isConnected: @Sendable () -> Bool
    private let journal: NotebookJournal?

    /// What became of the retired queue when this repository was built.
    nonisolated let legacyQueueState: NotebookLegacyQueue.State

    // MARK: In-memory cache

    private struct MemEntry<T: Sendable> {
        let value: T
        let storedAt: Date
        func isStale(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(storedAt) >= ttl
        }
    }

    /// The server's list as last read (complete), before the local overlay.
    private var memEntries: MemEntry<[NotebookEntry]>?
    private var memSavedIds: MemEntry<[String]>?
    private let entriesTTL: TimeInterval = 3 * 60
    private let savedTTL: TimeInterval = 5 * 60

    /// Pages followed before a read is abandoned as malformed (2000 × 500).
    private static let maxPages = 2000

    // MARK: Init

    /// - Parameters:
    ///   - outbox: the hand-off to `SyncEngine`. `nil` only where nothing drains
    ///     (previews, tests): journaled rows are then held, never sent here.
    ///   - workPermit: the session's permit. Journal writes commit under it and a
    ///     measurement is re-validated against it before it is published.
    ///   - isConnected: the NET-02 probe. A write made with no path is journaled
    ///     and not handed off: a pass would spend one of the engine's terminal
    ///     attempts on every queued row (the `ReviewsRepository` rule). The
    ///     engine's own path monitor sends it on reconnect.
    public init(
        apiClient: some APIClientProtocol,
        accountId: String,
        modelContainer: ModelContainer? = nil,
        outbox: NotebookOutboxDispatcher? = nil,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        isConnected: @escaping @Sendable () -> Bool = { true }
    ) {
        self.apiClient = apiClient
        self.accountId = accountId
        self.modelContainer = modelContainer
        self.outbox = outbox
        self.workPermit = workPermit
        self.isConnected = isConnected
        self.journal = modelContainer.map { NotebookJournal(container: $0, accountId: accountId) }
        // Session start, before the engine's first drain: the migrated rows go
        // out with that drain whether or not the Notebook is ever opened.
        self.legacyQueueState = modelContainer.map {
            NotebookLegacyQueue.migrate(container: $0, accountId: accountId)
        } ?? .absent
    }

    // MARK: - Fetch notebook entries

    /// Every entry, following `nextCursor` until `hasMore` is false.
    ///
    /// A page that fails fails the read: a first page is never presented, or
    /// cached, as the complete notebook. Offline falls back to the cached list.
    /// Entries with an open delete are hidden (``hiddenEntryIds``).
    public func fetchEntries(forceRefresh: Bool = false) async throws -> [NotebookEntry] {
        if !forceRefresh, let entry = memEntries, !entry.isStale(ttl: entriesTTL) {
            return try overlaid(entry.value)
        }
        do {
            let entries = try await fetchAllPages()
            memEntries = MemEntry(value: entries, storedAt: Date())
            persistEntriesOnDisk(entries)
            return try overlaid(entries)
        } catch AppError.offline {
            if let cached = loadEntriesFromDisk() {
                memEntries = MemEntry(value: cached, storedAt: Date())
                return try overlaid(cached)
            }
            if let entry = memEntries { return try overlaid(entry.value) }
            throw AppError.offline
        }
    }

    private func fetchAllPages() async throws -> [NotebookEntry] {
        var entries: [NotebookEntry] = []
        var received = 0
        var cursor: String?
        var cursors = Set<String>()
        for _ in 0..<Self.maxPages {
            let page: NotebookResponse = try await apiClient.send(Endpoints.getNotebook(cursor: cursor))
            entries += page.entries
            received += page.receivedEntryCount
            // An envelope with no paging keys is the pre-pagination contract: the
            // whole list in one response. The deployed route always sends them.
            let isLast = page.hasMore == false || (page.hasMore == nil && page.nextCursor == nil)
            if isLast {
                // `totalCount` counts the whole filtered list (`route.ts:177`). A
                // mismatch means a page was missed or the list moved under the read.
                if let total = page.totalCount, total != received { throw Self.incompleteRead }
                return entries
            }
            guard let next = page.nextCursor, !next.isEmpty, cursors.insert(next).inserted else {
                throw Self.incompleteRead
            }
            cursor = next
        }
        throw Self.incompleteRead
    }

    private static var incompleteRead: AppError {
        .server(code: "notebook.read.incomplete", message: "", requestId: nil)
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
        if let entry = memEntries { return try? overlaid(entry.value) }
        return loadEntriesFromDisk().flatMap { try? overlaid($0) }
    }

    /// The list with every entry whose delete is still open hidden. Throws when
    /// the journal has never been readable: a list drawn without it would show
    /// deleted entries and unconfirmed edits as saved (V3-08).
    private func overlaid(_ entries: [NotebookEntry]) throws -> [NotebookEntry] {
        guard let rows = journalRows else { throw Self.incompleteRead }
        let hidden = Self.hiddenEntryIds(in: rows)
        guard !hidden.isEmpty else { return entries }
        return entries.filter { !hidden.contains($0.entryId) }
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

    /// Edit a first-class note's content and tags.
    ///
    /// The edit is journaled first (the reader's text is durable before anything
    /// is sent) and handed to `SyncEngine`, which sends
    /// `PATCH { id, content, tags }`. The entry is updated only once the server
    /// applied it; until then the text is shown from the journal and marked
    /// unsaved. A failure is thrown with the row still held.
    ///
    /// Any other id (a highlight, a bookmark, a derived note) cannot take a text
    /// edit. That is refused before transport: the text is still journaled, as a
    /// held row, so it is kept and counted, and the refusal is thrown.
    @discardableResult
    public func editEntry(entryId: String, content: String?, tags: [String]?) async throws -> NotebookEditResult {
        let bookId = memEntries?.value.first { $0.entryId == entryId }?.bookId ?? ""
        let payload = NotebookWritePayload(
            entryId: entryId, bookId: bookId, chapterId: "", type: "note", content: content, tags: tags
        )
        let representable = NotebookEntryID.isFirstClassNote(entryId)
        guard journal != nil else {
            guard representable else { throw NotebookMutationError.unsupportedByDeployedAPI }
            let endpoint = try Endpoints.patchNotebookEntry(
                entryId: entryId, body: NotebookUpdateRequest(content: content, tags: tags)
            )
            let _: NotebookUpdateResponse = try await apiClient.send(endpoint)
            return .confirmed(applyConfirmedEdit(entryId: entryId, content: content, tags: tags))
        }
        let held = representable ? nil : NotebookFailureCode.heldUnrepresentable
        let mutationId = try record(.notebookWrite, payload, heldAs: held)
        guard representable else { throw NotebookMutationError.unsupportedByDeployedAPI }
        switch try await handOff(mutationId) {
        case .confirmed:
            return .confirmed(applyConfirmedEdit(entryId: entryId, content: content, tags: tags))
        case .queued:
            return .queued
        }
    }

    // MARK: - Delete entry

    /// Delete an entry.
    ///
    /// Journaled, then handed off; `SyncEngine` sends `DELETE ?id=` (a highlight
    /// by its bare id, a first-class entry verbatim). While the delete is open —
    /// queued, in flight, or failed for a transient reason — the entry stays
    /// hidden even when a refresh still lists it (``hiddenEntryIds``). If the
    /// server refuses it, the entry comes back and the refusal is thrown.
    ///
    /// A derived entry (`note:<book>:<n>`, `bookmark:<book>:<n>:<i>`,
    /// `commitment:*`) has no delete route: refused before transport, journaled as
    /// a held row, and left on screen.
    @discardableResult
    public func deleteEntry(entryId: String) async throws -> NotebookWriteOutcome {
        let representable = NotebookEntryCapability.isDeletableId(entryId)
        guard journal != nil else {
            guard representable else { throw NotebookMutationError.unsupportedByDeployedAPI }
            let _: NotebookDeleteResponse = try await apiClient.send(Endpoints.deleteNotebookEntry(entryId: entryId))
            removeEntryFromCache(entryId: entryId)
            return .confirmed
        }
        let held = representable ? nil : NotebookFailureCode.heldUnrepresentable
        let mutationId = try record(.notebookDelete, NotebookDeletePayload(serverEntryId: entryId), heldAs: held)
        guard representable else { throw NotebookMutationError.unsupportedByDeployedAPI }
        let outcome = try await handOff(mutationId)
        if outcome == .confirmed { removeEntryFromCache(entryId: entryId) }
        return outcome
    }

    // MARK: - Toggle saved

    @discardableResult
    public func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
        guard journal != nil else {
            let endpoint = try Endpoints.toggleSaved(bookId: bookId, saved: saved)
            let resp: SavedBooksResponse = try await apiClient.send(endpoint)
            memSavedIds = MemEntry(value: resp.savedBookIds, storedAt: Date())
            persistSavedIdsOnDisk(resp.savedBookIds)
            return resp.savedBookIds
        }
        let mutationId = try record(.savedToggle, NotebookSavedToggleJournalPayload(bookId: bookId, saved: saved))
        if (try? await handOff(mutationId)) == .confirmed,
           let confirmed = try? await fetchSavedBookIds(forceRefresh: true) {
            return confirmed
        }
        return applySavedToggle(bookId: bookId, saved: saved)
    }

    // MARK: - Hand-off

    /// Journals one row under the session permit: a sign-out landing first
    /// writes nothing into the next account.
    private func record<P: Encodable>(_ kind: MutationKind, _ payload: P, heldAs code: String? = nil) throws -> String {
        guard let journal else { throw AppError.offline }
        let ticket = try workPermit.begin()
        return try workPermit.commit(ticket) { try journal.append(kind, payload, heldAs: code) }
    }

    /// Hands a just-journaled row to the dispatcher and reads back what it says.
    /// No path: journaled and queued, not handed off.
    private func handOff(_ mutationId: String) async throws -> NotebookWriteOutcome {
        guard let journal else { return .queued }
        let handedOff = outbox != nil && isConnected()
        if handedOff {
            await outbox?.drain()
        }
        switch try journal.state(of: mutationId) {
        case .applied: return .confirmed
        case .queued:
            // A pass ran and did not send it: it is held behind an earlier write
            // of the same entry that has not landed. Owed, and said as a failure
            // to save rather than as "offline".
            if handedOff { throw NotebookFailureCode.error(for: NotebookFailureCode.unknown) }
            return .queued
        case .failed(let code):
            if code == NotebookFailureCode.offline { return .queued }
            throw NotebookFailureCode.error(for: code)
        case .held(let code):
            throw NotebookFailureCode.error(for: code)
        }
    }

    /// Hands every journaled row of this account to the dispatcher. Not gated on
    /// the path probe: it is a deliberate request, like the engine's own drain.
    public func drainPendingMutations() async {
        await outbox?.drain()
        // A delete the pass applied leaves the journal, so it no longer hides its
        // entry: the next read must come from the server, not this copy.
        memEntries = nil
    }

    /// Try Again: re-sends every failed or retry-ceilinged notebook row a retry
    /// could land (`SyncEngine.retryNotebookWrites`). Rows held as
    /// unrepresentable stay held: re-sending them cannot succeed.
    public func retryBlockedMutations() async {
        await outbox?.retry()
    }

    // MARK: - Cache invalidation

    public func invalidateAll() {
        memEntries = nil
        memSavedIds = nil
    }

    // MARK: - Journal reads

    /// The journal as last read, so a read that fails later still shows the
    /// pending markers and queued deletes it held (V3-08). Rows only leave the
    /// journal when the server confirms them, so this can over-state pending
    /// work for a moment; it can never present unconfirmed work as saved.
    private var lastReadJournal: [NotebookJournalRow]?
    /// Replaces the journal read (tests only).
    private var journalReadOverride: (@Sendable () throws -> [NotebookJournalRow])?

    func overrideJournalReadForTesting(_ read: (@Sendable () throws -> [NotebookJournalRow])?) {
        journalReadOverride = read
    }

    /// This account's notebook rows: `[]` with no durable store (nothing can be
    /// journaled), the rows read now, the rows last read when this read fails,
    /// or `nil` (unknown, never empty) when the journal has never been readable.
    private var journalRows: [NotebookJournalRow]? {
        guard let journal else { return [] }
        do {
            let rows = try journalReadOverride?() ?? journal.rows()
            lastReadJournal = rows
            return rows
        } catch {
            log.error("Notebook journal unreadable")
            return lastReadJournal
        }
    }

    /// This account's notebook-family rows still in the journal, whatever their
    /// state; `nil` when the journal cannot be read (unknown, never 0).
    public var pendingMutationCount: Int? { journalRows?.count }

    /// The banner's measurement, published only if the session it was taken
    /// against is still the live one (`nil` otherwise: publish nothing).
    ///
    /// `unsaved` is SyncEngine's notebook-family count (quarantined + failed rows
    /// of this account: highlight creates, notes, Ask notes, captures, deletes,
    /// edits, saved toggles). It is `nil` — unknown — when the journal cannot be
    /// read or a legacy queue could not be decoded.
    public func unsavedWrites() async -> NotebookUnsavedWrites? {
        guard let ticket = try? workPermit.begin() else { return nil }
        let measured: NotebookUnsavedWrites
        if let outbox {
            let unsaved = try? await outbox.unsavedCount()
            let retryable = (try? await outbox.retryableCount()) ?? 0
            let legacyUnknown = legacyQueueState == .unreadable || legacyQueueState == .failed
            measured = NotebookUnsavedWrites(unsaved: legacyUnknown ? nil : unsaved, retryable: retryable)
        } else {
            // No dispatcher (previews, tests): nothing can be counted for real.
            measured = NotebookUnsavedWrites(unsaved: journal == nil ? 0 : nil, retryable: 0)
        }
        guard (try? workPermit.validate(ticket)) != nil else { return nil }
        return measured
    }

    /// ``unsavedWrites()``'s count: `nil` when unknown or no longer this session's.
    public var blockedMutationCount: Int? {
        get async { await unsavedWrites()?.unsaved }
    }

    /// ``unsavedWrites()``'s retryable count.
    public var retryableBlockedMutationCount: Int {
        get async { await unsavedWrites()?.retryable ?? 0 }
    }

    /// Entries whose delete is still open (queued, in flight, or failed for a
    /// transient reason): hidden from every list this repository returns.
    public var hiddenEntryIds: Set<String> {
        Self.hiddenEntryIds(in: journalRows ?? [])
    }

    private static func hiddenEntryIds(in rows: [NotebookJournalRow]) -> Set<String> {
        Set(rows.filter(\.isOpenDelete).compactMap(\.deleteEntryId).flatMap(listIds))
    }

    /// Entries carrying an unconfirmed edit or delete. Anything in this set is
    /// displayed as pending; it must never be presented as saved.
    public var unsyncedEntryIds: Set<String> {
        Set((journalRows ?? []).flatMap { row in (row.editEntryId ?? row.deleteEntryId).map(Self.listIds) ?? [] })
    }

    /// Every entry's still-journaled text (the latest edit), keyed by entry id.
    public var queuedEditContents: [String: String] {
        var byEntry: [String: String] = [:]
        for row in journalRows ?? [] {
            guard let entryId = row.editEntryId, let content = row.editContent else { continue }
            byEntry[entryId] = content
        }
        return byEntry
    }

    /// The text still journaled for a single entry, if any.
    public func queuedEditContent(forEntryId entryId: String) -> String? {
        queuedEditContents[entryId]
    }

    /// The ids a journaled server id appears under in the GET list: a highlight
    /// row may carry the bare id the routes key on.
    private static func listIds(_ id: String) -> [String] {
        id.contains(":") ? [id] : [id, NotebookEntryID.highlightPrefix + id]
    }

    // MARK: - Private helpers

    private func removeEntryFromCache(entryId: String) {
        if var entries = memEntries?.value {
            entries.removeAll { $0.entryId == entryId }
            memEntries = MemEntry(value: entries, storedAt: Date())
            persistEntriesOnDisk(entries)
        }
    }

    /// The server applied this text: the cached entry now carries it.
    private func applyConfirmedEdit(entryId: String, content: String?, tags: [String]?) -> NotebookEntry {
        guard var entries = memEntries?.value,
              let idx = entries.firstIndex(where: { $0.entryId == entryId }) else {
            return NotebookEntry(
                entryId: entryId, bookId: "", chapterId: nil, type: .note, content: content, quote: nil,
                createdAt: "", updatedAt: "", tags: tags, mutable: true
            )
        }
        let patched = entries[idx].replacingContent(content ?? entries[idx].content ?? "", tags: tags)
        entries[idx] = patched
        memEntries = MemEntry(value: entries, storedAt: Date())
        persistEntriesOnDisk(entries)
        return patched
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
}
