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

    /// The chapter with the progress it opened with. With no measured progress
    /// (cached without it, and offline) there is nothing honest to put in
    /// `ChapterResponse.progress`, so this throws ``AppError/offline``; the
    /// reader opens through ``openChapter(bookId:n:mode:)`` and reads it cached.
    public func getChapter(bookId: String, n: Int, mode: String?) async throws -> ChapterResponse {
        let opened = try await openChapter(bookId: bookId, n: n, mode: mode)
        guard let progress = opened.progress else {
            guard let server = await opened.serverProgress?.value else { throw AppError.offline }
            return ChapterResponse(chapter: opened.chapter, progress: server)
        }
        return ChapterResponse(chapter: opened.chapter, progress: progress)
    }

    public func openChapter(bookId: String, n: Int, mode: String?) async throws -> ReaderChapterOpen {
        let ticket = try workPermit.begin()
        // Cache-first: serve any cached chapter immediately.
        if let cached = try loadCachedChapter(bookId: bookId, n: n) {
            // Online, the open's one chapter GET revalidates in the background;
            // its progress is handed to the reader instead of being discarded.
            let serverProgress: Task<BookProgress?, Never>? = isConnected() ? Task {
                try? await fetchAndCacheChapter(bookId: bookId, n: n, mode: mode, ticket: ticket).progress
            } : nil
            return ReaderChapterOpen(chapter: cached.chapter, progress: cached.progress, serverProgress: serverProgress)
        }
        guard isConnected() else { throw AppError.offline }
        let response = try await fetchAndCacheChapter(bookId: bookId, n: n, mode: mode, ticket: ticket)
        return ReaderChapterOpen(chapter: response.chapter, progress: response.progress)
    }

    /// The cached chapter and its cached progress; progress is `nil` when none
    /// was cached. It is never made up.
    private func loadCachedChapter(bookId: String, n: Int) throws -> (chapter: Chapter, progress: BookProgress?)? {
        guard let container else { return nil }
        let ctx = ModelContext(container)
        // Use the composite rowId (has @Attribute(.unique) → SQLite index) instead of
        // querying on bookId+number, which are unindexed columns and force a table scan.
        let uid = accountID
        let rowId = CachedChapter.makeRowId(userId: uid, bookId: bookId, number: n)
        let descriptor = FetchDescriptor<CachedChapter>(predicate: #Predicate { $0.rowId == rowId })
        guard let row = try ctx.fetch(descriptor).first else { return nil }
        return (try row.toDomain(), try loadCachedProgress(bookId: bookId, userId: uid, ctx: ctx))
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

    /// Mints the session identity locally — the deployed route never returns one
    /// (`reading-sessions/route.ts:135`), so waiting on the server for it left
    /// `sessionId` permanently nil. No request is sent: a session "start" has no
    /// elapsed time, and the route only accepts an increment of at least 1 ms.
    public func startReadingSession(bookId: String, chapterId: String) async -> String? {
        UUID().uuidString
    }

    public func postReadingHeartbeat(
        bookId: String,
        chapterId: String,
        sessionId: String?,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await postReadingIncrement(
            event: "heartbeat",
            bookId: bookId,
            chapterId: chapterId,
            sessionId: sessionId,
            post: post
        )
    }

    public func endReadingSession(
        bookId: String,
        chapterId: String,
        sessionId: String?,
        post: ReadingSessionAccrual.PendingPost?
    ) async -> Bool {
        guard let post else { return false }
        return await postReadingIncrement(
            event: "end",
            bookId: bookId,
            chapterId: chapterId,
            sessionId: sessionId,
            post: post
        )
    }

    /// Sends one measured increment. Returns `true` only on a server-accepted
    /// post, so the caller keeps unrecorded time banked instead of discarding it.
    private func postReadingIncrement(
        event: String,
        bookId: String,
        chapterId: String,
        sessionId: String?,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        // Offline is not a failure to record — the increment stays banked and is
        // posted, still carrying its original `occurredAt`, once connectivity returns.
        guard isConnected() else { return false }
        // Nothing has gone on the wire yet, so this increment is provably
        // unrecorded: hand it back rather than treating it as possibly recorded.
        guard !Task.isCancelled else { return false }
        do {
            let endpoint = try Endpoints.postReadingSessionEvent(
                event: event,
                bookId: bookId,
                chapterId: chapterId,
                sessionId: sessionId,
                increment: post.increment
            )
            // The key carries the accrual token so a retry is CORRELATABLE in
            // request logs. It is not a dedupe guarantee: the deployed route
            // reads no Idempotency-Key header and performs an unconditional
            // `ADD totalActiveMs :delta`
            // (app/app/api/book/_lib/book-metrics-repo.ts:111), so any delivery
            // that reaches the handler is counted. Not sending the same interval
            // twice is therefore the client's job, and belongs to the accrual's
            // single-flight latch (ReadingSessionAccrual.beginPost), not to this
            // key. The missing server-side dedupe is an OPEN backend drift in
            // contracts/native-ios/v1/contract-drift-ledger.json
            // (reading-sessions.post, dimension idempotency).
            let _: ReadingSessionAcceptedResponse = try await client.send(
                endpoint,
                idempotencyKey: "reading-session:\(sessionId ?? "local"):\(post.token)"
            )
            return true
        } catch is CancellationError {
            // **Cancellation is not rejection.** `APIClient` normalises a
            // cancelled transport into `CancellationError`. The request may
            // already have been committed by the server, and the route accepts no
            // idempotency key, so re-offering it would credit the same minutes
            // twice. Answering "accepted" treats the interval as possibly
            // recorded and retires it. That is the stated trade: losing the tail
            // of one window is a smaller lie than inflating a reader's minutes
            // (AGENTS §9 — handle `CancellationError` separately from
            // user-facing failures).
            //
            // Caveat, stated rather than hidden: the same missing idempotency key
            // means a response lost AFTER the server committed it — a dropped
            // connection rather than a cancellation — is still indistinguishable
            // from a rejection and is retried. Closing that needs a server-side
            // dedupe key; it is an OPEN backend drift in the ledger
            // (reading-sessions.post, dimension idempotency).
            logger.debug("Reading increment cancelled in flight; not re-sent.")
            return true
        } catch let error as URLError where error.code == .cancelled {
            // Defensive: a client that does not normalise cancellation.
            logger.debug("Reading increment cancelled in flight; not re-sent.")
            return true
        } catch {
            logger.debug("Reading increment post failed (suppressed): \(error.localizedDescription)")
            return false
        }
    }

    /// The SYNC-03 outbox row for one unaccepted increment.
    ///
    /// Field-for-field the JSON shape of `SyncEngine.ReadingSessionPayload`,
    /// reconstructed here because the reader must not depend on the sync
    /// package (the cursor path does the same). Both sides use a plain
    /// `JSONEncoder`/`JSONDecoder`, so `occurredAt` round-trips exactly.
    private struct ReadingSessionOutboxPayload: Codable {
        let event: String
        let bookId: String
        let chapterId: String
        let sessionId: String?
        let deltaMs: Int
        let occurredAt: Date?
    }

    public func enqueueUnpostedReadingSession(
        bookId: String,
        chapterId: String,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        guard let container else { return false }
        // Deterministic identity: re-offering the same interval (a retried
        // teardown, a relaunch that replays the same accrual token) must not
        // add a second additive increment.
        //
        // `sessionId` is what makes it an identity rather than a collision.
        // The accrual mints `post.token` from a counter that restarts at 1 per
        // reader model, so book+chapter+token alone repeats across sittings.
        // This id therefore may never fall back to a shared constant: two
        // sittings would produce the SAME id, the second insert would find the
        // first row, and its measured time would be reported durable and
        // silently dropped. The type refuses that at compile time — the
        // parameter is non-optional and the caller passes an identity unique to
        // the token space (`ReaderModel.readingSessionIdentity`).
        let mutationId = "reading-session:\(bookId):\(chapterId):"
            + "\(sessionId):\(post.token)"
        do {
            let ctx = ModelContext(container)
            var existing = FetchDescriptor<PendingMutation>(
                predicate: #Predicate { $0.mutationId == mutationId }
            )
            existing.fetchLimit = 1
            if try ctx.fetch(existing).isEmpty == false { return true }
            let mutation = try PendingMutation.make(
                mutationId: mutationId,
                userId: accountID,
                kind: .readingSession,
                payload: ReadingSessionOutboxPayload(
                    event: "end",
                    bookId: bookId,
                    chapterId: chapterId,
                    sessionId: sessionId,
                    deltaMs: post.deltaMs,
                    occurredAt: post.occurredAt
                )
            )
            ctx.insert(mutation)
            try ctx.save()
            return true
        } catch {
            // Not durable, so the caller must keep the time banked rather than
            // report it recorded.
            logger.debug("Reading increment enqueue failed: \(error.localizedDescription)")
            return false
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

    /// Bypasses `URLCache`: this read exists to see a change the server just made.
    public func fetchBookProgress(bookId: String) async throws -> BookProgress? {
        let ticket = try workPermit.begin()
        let rows: ReaderProgressRows = try await client.sendBypassingCache(Endpoints.getProgressOverview())
        try workPermit.validate(ticket)
        return rows.books.first { $0.bookId == bookId }?.progress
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

// Response types
//
// `POST /book/me/reading-sessions` answers `{ readingDay, trackedMinutesToday }`
// — see ``ReadingSessionAcceptedResponse`` in Networking. The former local
// `ReadingSessionResponse { sessionId }` decoded a key the route never emits.
