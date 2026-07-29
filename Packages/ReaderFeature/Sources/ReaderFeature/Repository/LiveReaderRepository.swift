import Foundation
import SwiftData
import Models
import Networking
import Persistence
import CoreKit
import os

/// Main-actor owner for the non-Sendable UserDefaults-backed position store.
@MainActor
private final class ReaderPositionStore {
    private let storage: KeyValueStore

    init(_ store: KeyValueStore) {
        storage = store
    }

    func set(_ value: Int, forKey key: String) throws {
        try storage.set(value, forKey: key)
    }

    func value(forKey key: String) -> Int? {
        storage.value(Int.self, forKey: key)
    }
}

/// Raised when a durable write has nowhere to go — no offline store is attached.
/// Callers must treat the write as uncommitted rather than assume success.
struct ReaderPersistenceUnavailable: Error {}

// MARK: - Live implementation

/// Production `ReaderRepository` — cache-first, offline-capable.
///
/// **Read-through cache strategy**
/// - `getChapter`: reads from ``CachedChapter`` first; background-fetches when
///   online. Throws ``AppError/offline`` when no cache and the device is offline.
/// - `getBookState`: reads from ``CachedBookState`` first; background-fetches when
///   online.
/// - Cursor patches are queued as ``MutationKind/progressCursor`` when offline or
///   when a retryable transport/service failure means the write did not land.
/// - Reading time is reported as a delta and reports what the server recorded, so
///   an unrecorded delta stays with the caller instead of vanishing.
///
public struct LiveReaderRepository: ReaderRepository, Sendable {
    private let client: any APIClientProtocol
    private let positionStore: ReaderPositionStore
    private let container: ModelContainer?
    /// Point-in-time connectivity check. Production binds this to the shared
    /// ``ReachabilityService``; tests bind it to a literal so the online *and*
    /// offline branches are selectable without a real network path — an
    /// `NWPathMonitor` that has not yet delivered its first update reports
    /// "offline", which otherwise makes the online branches untestable.
    /// Mirrors `LiveLibraryRepository` / `LiveQuizRepository`.
    private let isConnected: @Sendable () -> Bool
    private let accountID: String
    private let workPermit: SessionWorkPermit
    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "ReaderRepository")

    /// - Parameter connectivityCheck: overrides the reachability probe. Tests
    ///   inject a deterministic path status; production leaves it `nil` and the
    ///   shared ``ReachabilityService`` answers.
    @MainActor
    public init(
        client: any APIClientProtocol,
        store: KeyValueStore = KeyValueStore(),
        container: ModelContainer? = nil,
        reachability: ReachabilityService,
        accountID: String,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        connectivityCheck: (@Sendable () -> Bool)? = nil
    ) {
        self.init(
            client: client,
            store: store,
            container: container,
            isConnected: connectivityCheck ?? { reachability.isConnectedSync },
            accountID: accountID,
            workPermit: workPermit
        )
    }

    /// Designated initializer. Internal so tests can drive both connectivity
    /// branches directly; production goes through the ``ReachabilityService`` overload.
    @MainActor
    init(
        client: any APIClientProtocol,
        store: KeyValueStore,
        container: ModelContainer?,
        isConnected: @escaping @Sendable () -> Bool,
        accountID: String,
        workPermit: SessionWorkPermit
    ) {
        self.client = client
        self.positionStore = ReaderPositionStore(store)
        self.container = container
        self.isConnected = isConnected
        self.accountID = accountID
        self.workPermit = workPermit
    }

    // MARK: - Chapter loading

    public func getChapter(bookId: String, n: Int, mode: String?) async throws -> ChapterResponse {
        let ticket = try workPermit.begin()
        // Cache-first: serve any cached chapter immediately.
        if let cached = try loadCachedChapter(bookId: bookId, n: n) {
            if isConnected() {
                Task {
                    try? await fetchAndCacheChapter(
                        bookId: bookId,
                        n: n,
                        mode: mode,
                        ticket: ticket
                    )
                }
            }
            return cached
        }
        guard isConnected() else { throw AppError.offline }
        return try await fetchAndCacheChapter(bookId: bookId, n: n, mode: mode, ticket: ticket)
    }

    private func loadCachedChapter(bookId: String, n: Int) throws -> ChapterResponse? {
        guard let container else { return nil }
        let ctx = ModelContext(container)
        // Use the composite rowId (has @Attribute(.unique) → SQLite index) instead of
        // querying on bookId+number, which are unindexed columns and force a table scan.
        let uid = accountID
        let rowId = CachedChapter.makeRowId(userId: uid, bookId: bookId, number: n)
        let descriptor = FetchDescriptor<CachedChapter>(predicate: #Predicate { $0.rowId == rowId })
        guard let row = try ctx.fetch(descriptor).first else { return nil }
        let chapter = try row.toDomain()
        let progress = try loadCachedProgress(bookId: bookId, userId: uid, ctx: ctx)
            ?? .placeholder(chapterNumber: n)
        return ChapterResponse(chapter: chapter, progress: progress)
    }

    // userId is threaded from the caller so both reads hit the same indexed rowId format.
    private func loadCachedProgress(bookId: String, userId: String, ctx: ModelContext) throws -> BookProgress? {
        // rowId format mirrors the write path: "\(userId):\(bookId)" with @Attribute(.unique).
        let rowId = "\(userId):\(bookId)"
        let descriptor = FetchDescriptor<CachedProgress>(predicate: #Predicate { $0.rowId == rowId })
        return try ctx.fetch(descriptor).first.flatMap { try? $0.toDomain() }
    }

    @discardableResult
    private func fetchAndCacheChapter(
        bookId: String,
        n: Int,
        mode: String?,
        ticket: UInt64
    ) async throws -> ChapterResponse {
        let endpoint = Endpoints.getChapter(bookId: bookId, n: n, mode: mode)
        let response: ChapterResponse = try await client.send(endpoint)
        if let container {
            try workPermit.commit(ticket) {
                try cacheChapterResponse(response, bookId: bookId, n: n, in: container)
            }
        }
        return response
    }

    private func cacheChapterResponse(
        _ response: ChapterResponse,
        bookId: String,
        n: Int,
        in container: ModelContainer
    ) throws {
        let ctx = ModelContext(container)
        let uid = accountID

        // Cache the chapter content.
        let rowId = CachedChapter.makeRowId(userId: uid, bookId: bookId, number: n)
        let chapterDescriptor = FetchDescriptor<CachedChapter>(
            predicate: #Predicate { $0.rowId == rowId }
        )
        let chapterData = try JSONEncoder().encode(response.chapter)
        let chapterJSON = String(bytes: chapterData, encoding: .utf8) ?? ""
        if let existing = try ctx.fetch(chapterDescriptor).first {
            existing.dataJSON = chapterJSON
            existing.cachedAt = Date()
        } else {
            let row = CachedChapter(
                rowId: rowId,
                userId: uid,
                bookId: bookId,
                number: n,
                dataJSON: chapterJSON
            )
            ctx.insert(row)
        }

        // Cache progress alongside the chapter.
        try cacheProgress(response.progress, bookId: bookId, userId: uid, ctx: ctx)

        try ctx.save()
    }

    private func cacheProgress(
        _ progress: BookProgress,
        bookId: String,
        userId: String,
        ctx: ModelContext
    ) throws {
        let rowId = "\(userId):\(bookId)"
        let descriptor = FetchDescriptor<CachedProgress>(
            predicate: #Predicate { $0.rowId == rowId }
        )
        let data = try JSONEncoder().encode(progress)
        let json = String(bytes: data, encoding: .utf8) ?? ""
        if let existing = try ctx.fetch(descriptor).first {
            existing.dataJSON = json
            existing.cachedAt = Date()
        } else {
            ctx.insert(CachedProgress(
                rowId: rowId,
                userId: userId,
                bookId: bookId,
                dataJSON: json
            ))
        }
    }

    // MARK: - Cursor patch

    /// Advances the server cursor, or durably queues the advance.
    ///
    /// Throws only when the advance is neither applied nor persisted for later
    /// convergence. A dropped connection or an unhealthy service is queued as a
    /// ``MutationKind/progressCursor`` mutation on the book's causal stream, so
    /// the reader's place converges on reconnect instead of being lost — a
    /// transient failure never silently discards a reading position (AGENTS §15).
    public func patchBookCursor(bookId: String, chapterId: String) async throws {
        let ticket = try workPermit.begin()
        guard isConnected() else {
            // Queue cursor update for sync when back online.
            try workPermit.commit(ticket) {
                try enqueueCursorMutation(bookId: bookId, chapterId: chapterId)
            }
            return
        }
        let endpoint = try Endpoints.patchBookCursor(bookId: bookId, chapterId: chapterId)
        do {
            let _: BookStateResponse = try await client.send(endpoint)
        } catch let error as AppError where error.isRetryable {
            do {
                try workPermit.commit(ticket) {
                    try enqueueCursorMutation(bookId: bookId, chapterId: chapterId)
                }
            } catch {
                // Nowhere durable to put it: report the failure so the caller
                // keeps treating the advance as uncommitted and retries.
                logger.error("Cursor advance could not be queued for later sync.")
                throw AppError.offline
            }
        }
    }

    private func enqueueCursorMutation(bookId: String, chapterId: String) throws {
        guard let container else { throw ReaderPersistenceUnavailable() }
        let ctx = ModelContext(container)
        let uid = accountID
        struct CursorPayload: Codable {
            let bookId: String
            let chapterId: String
        }
        let mutation = try PendingMutation.make(
            userId: uid,
            kind: .progressCursor,
            payload: CursorPayload(bookId: bookId, chapterId: chapterId)
        )
        ctx.insert(mutation)
        try ctx.save()
    }

    // MARK: - Queued writes

    /// Counts this account's outbox rows that are still waiting on the network.
    ///
    /// Quarantined rows are excluded — they are held for operator recovery and
    /// will not drain on reconnect, so counting them in the offline pill would
    /// promise a sync that is not coming. A store that cannot be read answers
    /// `0`: the screen then makes no claim about queued work rather than a false
    /// one (`ReaderRepository.pendingWriteCount`).
    public func pendingWriteCount() async -> Int {
        guard let container else { return 0 }
        let uid = accountID
        let quarantined = MutationStatus.quarantined.rawValue
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == uid && $0.statusRaw != quarantined }
        )
        let ctx = ModelContext(container)
        return (try? ctx.fetchCount(descriptor)) ?? 0
    }

    // MARK: - Reading time

    /// Reports `deltaMs` of active reading time and answers how much of it the
    /// caller must stop holding.
    ///
    /// The return value is the whole point: a report the server *rejected* answers
    /// `0`, so ``ReadingSessionController`` keeps the delta and folds it into the
    /// next report instead of quietly losing it — and, because the caller claims
    /// the delta before this call, a retry cannot bill the same milliseconds twice
    /// on the client side.
    ///
    /// **Cancellation is not rejection.** A request cancelled while it was in
    /// flight may already have been committed by the server, and the route accepts
    /// no idempotency key (verified in the deployed handler: it reads `bookId`,
    /// `deltaMs` and `occurredAt` and nothing else), so re-sending it would credit
    /// the same minutes twice. Cancellation therefore answers `delta` — the time
    /// is treated as possibly recorded and dropped rather than re-reported. That
    /// is the controller's stated policy: losing the tail of one window is a
    /// smaller lie than inflating a reader's minutes (AGENTS §9 — handle
    /// `CancellationError` separately from user-facing failures). Cancellation
    /// noticed *before* anything was sent answers `0`, because nothing can have
    /// been recorded and the time is genuinely still owed.
    ///
    /// Caveat, stated rather than hidden: the same missing idempotency key means a
    /// response lost *after* the server committed it — a dropped connection rather
    /// than a cancellation — is still indistinguishable from a rejection and would
    /// be re-reported. Closing that requires a server-side dedupe key and is not
    /// something the client can assert on its own.
    public func reportReadingTime(bookId: String, deltaMs: Int, occurredAt: Date) async -> Int {
        guard deltaMs >= ReadingTimeLimits.minDeltaMs else { return 0 }
        // Never send more than the route accepts; the remainder stays with the
        // caller and is reported next time rather than being clamped away.
        let delta = min(deltaMs, ReadingTimeLimits.maxDeltaMs)
        guard isConnected() else { return 0 }
        // Nothing has gone on the wire yet, so this delta is provably unrecorded:
        // hand it back rather than dropping it as "possibly recorded".
        guard !Task.isCancelled else { return 0 }
        do {
            let endpoint = try Endpoints.postReadingSessionEvent(
                bookId: bookId,
                deltaMs: delta,
                occurredAt: occurredAt
            )
            // The response (`{ readingDay, trackedMinutesToday }`) drives nothing
            // in the reader, so it is not modelled — accepting the status is the
            // whole signal this call needs.
            _ = try await client.sendData(endpoint)
            return delta
        } catch is CancellationError {
            // `APIClient` normalises a cancelled transport into `CancellationError`.
            logger.debug("Reading time report cancelled in flight; not re-sent.")
            return delta
        } catch let error as URLError where error.code == .cancelled {
            // Defensive: a client that does not normalise cancellation.
            logger.debug("Reading time report cancelled in flight; not re-sent.")
            return delta
        } catch {
            logger.debug("Reading time not recorded; it stays pending: \(error.localizedDescription)")
            return 0
        }
    }

    // MARK: - Book state

    public func getBookState(bookId: String) async throws -> BookStateResponse {
        let ticket = try workPermit.begin()
        if let cached = try loadCachedBookState(bookId: bookId) {
            if isConnected() {
                Task { try? await fetchAndCacheBookState(bookId: bookId, ticket: ticket) }
            }
            return cached
        }
        guard isConnected() else { throw AppError.offline }
        return try await fetchAndCacheBookState(bookId: bookId, ticket: ticket)
    }

    private func loadCachedBookState(bookId: String) throws -> BookStateResponse? {
        guard let container else { return nil }
        let ctx = ModelContext(container)
        // Use indexed rowId (same format as the write path) to avoid a full table scan.
        let uid = accountID
        let rowId = "\(uid):\(bookId)"
        let descriptor = FetchDescriptor<CachedBookState>(predicate: #Predicate { $0.rowId == rowId })
        return try ctx.fetch(descriptor).first.flatMap { try? $0.toDomain() }
    }

    @discardableResult
    private func fetchAndCacheBookState(
        bookId: String,
        ticket: UInt64
    ) async throws -> BookStateResponse {
        let endpoint = Endpoints.getBookState(bookId: bookId)
        let response: BookStateResponse = try await client.send(endpoint)
        if let container {
            try workPermit.commit(ticket) {
                try storeBookState(response, bookId: bookId, in: container)
            }
        }
        return response
    }

    private func storeBookState(
        _ response: BookStateResponse,
        bookId: String,
        in container: ModelContainer
    ) throws {
        let ctx = ModelContext(container)
        let uid = accountID
        let rowId = "\(uid):\(bookId)"
        let descriptor = FetchDescriptor<CachedBookState>(
            predicate: #Predicate { $0.rowId == rowId }
        )
        let data = try JSONEncoder().encode(response)
        let json = String(bytes: data, encoding: .utf8) ?? ""
        if let existing = try ctx.fetch(descriptor).first {
            existing.dataJSON = json
            existing.cachedAt = Date()
        } else {
            ctx.insert(CachedBookState(
                rowId: rowId,
                userId: uid,
                bookId: bookId,
                dataJSON: json
            ))
        }
        try ctx.save()
    }

    // MARK: - Book manifest

    public func getBookManifest(bookId: String) async throws -> BookManifest {
        try await client.send(Endpoints.getBook(id: bookId))
    }

    // MARK: - Position persistence

    @MainActor
    public func saveScrollPosition(bookId: String, chapterNumber: Int, blockIndex: Int) {
        guard let ticket = try? workPermit.begin() else { return }
        let key = positionKey(bookId: bookId, chapterNumber: chapterNumber)
        try? workPermit.commit(ticket) {
            try positionStore.set(blockIndex, forKey: key)
        }
    }

    @MainActor
    public func loadScrollPosition(bookId: String, chapterNumber: Int) -> Int? {
        let key = positionKey(bookId: bookId, chapterNumber: chapterNumber)
        return positionStore.value(forKey: key)
    }

    // MARK: - Private

    private func positionKey(bookId: String, chapterNumber: Int) -> String {
        "reader.position.v1.\(accountID).\(bookId).\(chapterNumber)"
    }
}

// MARK: - BookProgress placeholder

private extension BookProgress {
    static func placeholder(chapterNumber: Int) -> BookProgress {
        BookProgress(
            currentChapterNumber: chapterNumber,
            unlockedThroughChapterNumber: chapterNumber,
            completedChapters: [],
            bestScoreByChapter: [:],
            preferredVariant: nil,
            progressRev: nil
        )
    }
}
