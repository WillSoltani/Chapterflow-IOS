import Foundation
import SwiftData
import Models
import Networking
import Persistence
import CoreKit
import os

// MARK: - DownloadManager

enum DownloadManagerLifecycleState: Sendable, Equatable {
    case active
    case paused
    case invalidated
}

struct DownloadManagerLifecycleSnapshot: Sendable, Equatable {
    let state: DownloadManagerLifecycleState
    let activeTaskCount: Int
}

/// An actor that manages book downloads: fetches manifests, chapters, quizzes,
/// and audio segments; stores them in SwiftData / FileStore; tracks progress via
/// `AsyncStream`; and enforces a configurable storage cap with LRU eviction.
///
/// It is the single owner of download truth for one account. Every inventory
/// read reconciles the durable records against the file store first, so no
/// surface can render a claim (available offline, N megabytes used) that the
/// device cannot back.
///
/// Conforms to `DownloadInfoProviding` so the Settings screen can query and
/// delete downloads without taking a dependency on the full actor.
public actor DownloadManager: DownloadInfoProviding {

    typealias ProgressSink = @Sendable (DownloadProgress) async -> Void

    typealias DownloadOperation = @Sendable (
        _ bookId: String,
        _ userID: String,
        _ emit: ProgressSink
    ) async throws -> Void

    /// One in-flight download and everyone watching it.
    ///
    /// Subscribers are per-run: a screen that goes away removes only its own
    /// continuation, and a run that ends finishes only the streams it owns.
    private struct DownloadRun {
        let id: UUID
        var task: Task<Void, Never>?
        var subscribers: [UUID: AsyncStream<DownloadProgress>.Continuation] = [:]
        var lastProgress: DownloadProgress?
        /// Set the moment a terminal event is published, so a tap arriving while
        /// the run winds down starts a NEW run instead of joining a dead one.
        var isTerminal = false
    }

    // MARK: - Dependencies

    let container: ModelContainer
    let fileStore: FileStore
    let apiClient: any APIClientProtocol
    let preferences: AppPreferences
    private let workPermit: SessionWorkPermit
    let segmentSession: any SegmentDownloading
    /// Whether the device is on Wi-Fi right now.
    ///
    /// Injected rather than read from the OS inside the transfer, so the
    /// Wi-Fi-only refusal — a failure users really hit, on cellular, before any
    /// durable record exists — is reachable from a test.
    let isOnWifi: @Sendable () -> Bool
    private let downloadOperation: DownloadOperation?
    private let beforeDeleteCommit: (@Sendable () async -> Void)?
    private let deleteCommitObserver: (@Sendable () -> Void)?

    /// Privacy-safe identifier for the account-bound background URLSession.
    public nonisolated let backgroundSessionIdentifier: String

    // MARK: - Active run registry

    private var runs: [String: DownloadRun] = [:]
    private var startedRunCounts: [String: Int] = [:]
    /// Readable across this module's `DownloadManager` files; only this file
    /// may move it, so the account lifetime stays owned in one place.
    private(set) var lifecycleState: DownloadManagerLifecycleState = .active

    var acceptsNewWork: Bool { lifecycleState == .active }

    // MARK: - Logger

    let logger = Logger(subsystem: "com.chapterflow.ios", category: "DownloadManager")

    // MARK: - Init

    public init(
        resources: AccountPersistenceResources,
        apiClient: any APIClientProtocol,
        preferences: AppPreferences,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) {
        let segmentSession = SegmentDownloadSession(
            accountNamespace: resources.storageNamespace
        )
        self.container = resources.controller.container
        self.fileStore = resources.downloadFileStore
        self.apiClient = apiClient
        self.preferences = preferences
        self.workPermit = workPermit
        self.segmentSession = segmentSession
        self.isOnWifi = { NetworkReachability.isOnWifi() }
        self.downloadOperation = nil
        self.beforeDeleteCommit = nil
        self.deleteCommitObserver = nil
        self.backgroundSessionIdentifier = segmentSession.sessionIdentifier
    }

    init(
        resources: AccountPersistenceResources,
        apiClient: any APIClientProtocol,
        preferences: AppPreferences,
        segmentSession: any SegmentDownloading,
        downloadOperation: DownloadOperation?,
        beforeDeleteCommit: (@Sendable () async -> Void)? = nil,
        deleteCommitObserver: (@Sendable () -> Void)? = nil,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        isOnWifi: @escaping @Sendable () -> Bool = { NetworkReachability.isOnWifi() }
    ) {
        self.container = resources.controller.container
        self.fileStore = resources.downloadFileStore
        self.apiClient = apiClient
        self.preferences = preferences
        self.segmentSession = segmentSession
        self.isOnWifi = isOnWifi
        self.downloadOperation = downloadOperation
        self.beforeDeleteCommit = beforeDeleteCommit
        self.deleteCommitObserver = deleteCommitObserver
        self.workPermit = workPermit
        self.backgroundSessionIdentifier = segmentSession.sessionIdentifier
    }

    var lifecycleSnapshotForTesting: DownloadManagerLifecycleSnapshot {
        DownloadManagerLifecycleSnapshot(
            state: lifecycleState,
            activeTaskCount: runs.count
        )
    }

    /// How many transfer runs this manager has actually started for a book.
    /// A repeated tap must not increase it.
    func startedRunCountForTesting(bookId: String) -> Int {
        startedRunCounts[bookId] ?? 0
    }

    // MARK: - Account lifetime

    /// Cancels and awaits every tracked download while continuing to accept future work.
    public func cancelAll() async {
        guard lifecycleState != .invalidated else { return }
        await cancelAndAwaitActiveTasks(invalidateSegmentSession: false)
    }

    /// Quiesces this account's downloads. Durable records and files are retained.
    public func pause() async {
        guard lifecycleState == .active else { return }
        lifecycleState = .paused
        workPermit.quiesce()
        await cancelAndAwaitActiveTasks(invalidateSegmentSession: false)
    }

    /// Resumes this same account's manager after a reversible pause.
    public func resume() {
        guard lifecycleState == .paused else { return }
        workPermit.resume()
        lifecycleState = .active
    }

    /// Permanently invalidates this account manager and rejects all future work.
    public func invalidate() async {
        guard lifecycleState != .invalidated else { return }
        lifecycleState = .invalidated
        workPermit.invalidate()
        await cancelAndAwaitActiveTasks(invalidateSegmentSession: true)
    }

    // MARK: - Public API

    /// Starts a book download, or joins the one already running for this book,
    /// and returns a stream of progress events.
    ///
    /// Single-flight per book: a repeated tap attaches to the transfer already
    /// in flight instead of cancelling and restarting it, so rapid taps can
    /// neither duplicate work nor lose the progress already made.
    ///
    /// The returned stream is an OBSERVER. Dropping it (navigating away, the
    /// screen being torn down) unsubscribes and nothing more — a download the
    /// user asked for is never silently abandoned because a view went away.
    /// Stopping a transfer is an explicit act: ``cancelDownload(bookId:userId:)``.
    public func downloadBook(bookId: String, userId: String) async -> AsyncStream<DownloadProgress> {
        guard lifecycleState == .active else {
            return inactiveProgressStream(bookId: bookId)
        }

        let stream = AsyncStream<DownloadProgress>.makeStream()
        let subscriberID = UUID()

        if let existing = runs[bookId] {
            guard existing.isTerminal else {
                attach(subscriberID: subscriberID, continuation: stream.continuation, bookId: bookId)
                return stream.stream
            }
            // The previous run already delivered its outcome; release its
            // observers now so the replacement owns this book cleanly.
            runs.removeValue(forKey: bookId)
            finish(existing)
        }

        let runID = UUID()
        runs[bookId] = DownloadRun(id: runID)
        attach(subscriberID: subscriberID, continuation: stream.continuation, bookId: bookId)
        startedRunCounts[bookId, default: 0] += 1
        publish(DownloadProgress(bookId: bookId, phase: .queued, fractionCompleted: 0))

        let operation = downloadOperation
        let task: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            // Everything this run does — including the cap enforcement that
            // follows a completed transfer — is tagged with the book it belongs
            // to. That tag is what stops any deletion reached from in here from
            // waiting on this very task. See ``DownloadRunContext``.
            await DownloadRunContext.$executingRunBookId.withValue(bookId) {
                do {
                    if let operation {
                        try await operation(bookId, userId) { [weak self] progress in
                            await self?.publish(progress)
                        }
                    } else {
                        try await self.performDownload(bookId: bookId, userId: userId)
                    }
                } catch is CancellationError {
                    // Cancellation is a benign stop, never a user-facing failure.
                } catch {
                    await self.publishFailure(bookId: bookId, userId: userId, error: error)
                }
                await self.runDidFinish(bookId: bookId, runID: runID)
            }
        }
        runs[bookId]?.task = task
        return stream.stream
    }

    /// Stops an in-progress download at the user's explicit request.
    ///
    /// Whatever was already stored stays on the device and stays accounted for,
    /// so the record settles as interrupted-but-resumable rather than failed:
    /// the next attempt continues from here instead of starting over.
    ///
    /// A cancel is also recorded as distinct from an app-kill interruption. The
    /// record leaves `.downloading`, so the background processing lane — which
    /// exists to repair transfers the app never got to finish — cannot silently
    /// restart the one the user just stopped.
    public func cancelDownload(bookId: String, userId: String) async {
        guard let run = runs.removeValue(forKey: bookId) else { return }
        run.task?.cancel()
        await run.task?.value
        finish(run)
        guard lifecycleState == .active else { return }
        let bg = BackgroundStore(modelContainer: container)
        _ = try? await bg.reconcileDownload(bookId: bookId, userId: userId, fileStore: fileStore)
        try? await bg.markDownloadStopped(bookId: bookId, userId: userId)
    }

    /// Attaches to the transfer already in flight for this book, or returns
    /// `nil` when nothing is running.
    ///
    /// Unlike ``downloadBook(bookId:userId:)`` this never starts work, so a
    /// screen re-entered mid-transfer can follow the run it finds without a
    /// re-appearance ever becoming a download the user did not ask for.
    public func observeDownload(bookId: String) -> AsyncStream<DownloadProgress>? {
        guard lifecycleState == .active,
              let run = runs[bookId], !run.isTerminal else { return nil }
        let stream = AsyncStream<DownloadProgress>.makeStream()
        attach(subscriberID: UUID(), continuation: stream.continuation, bookId: bookId)
        return stream.stream
    }

    private func attach(
        subscriberID: UUID,
        continuation: AsyncStream<DownloadProgress>.Continuation,
        bookId: String
    ) {
        runs[bookId]?.subscribers[subscriberID] = continuation
        if let last = runs[bookId]?.lastProgress {
            continuation.yield(last)
        }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.detach(subscriberID: subscriberID, bookId: bookId) }
        }
    }

    private func detach(subscriberID: UUID, bookId: String) {
        runs[bookId]?.subscribers.removeValue(forKey: subscriberID)
    }

    /// Delivers one progress event to every screen watching this book.
    func publish(_ progress: DownloadProgress) {
        guard var run = runs[progress.bookId] else { return }
        run.lastProgress = progress
        switch progress.phase {
        case .complete, .failed:
            run.isTerminal = true
        case .queued, .fetchingManifest, .downloadingChapters, .downloadingAudio:
            break
        }
        runs[progress.bookId] = run
        for continuation in run.subscribers.values {
            continuation.yield(progress)
        }
    }

    private func publishFailure(bookId: String, userId: String, error: any Error) async {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if lifecycleState == .active {
            let bg = BackgroundStore(modelContainer: container)
            try? await bg.markDownloadFailed(bookId: bookId, userId: userId, message: message)
        }
        publish(DownloadProgress(
            bookId: bookId,
            phase: .failed(message),
            fractionCompleted: runs[bookId]?.lastProgress?.fractionCompleted ?? 0
        ))
    }

    private func cancelAndAwaitActiveTasks(invalidateSegmentSession: Bool) async {
        let retained = Array(runs.values)
        runs.removeAll()
        retained.forEach { $0.task?.cancel() }

        if invalidateSegmentSession {
            await segmentSession.invalidate()
        } else {
            await segmentSession.cancelAll()
        }

        for run in retained {
            await run.task?.value
            finish(run)
        }
    }

    private func runDidFinish(bookId: String, runID: UUID) {
        guard let run = runs[bookId], run.id == runID else { return }
        runs.removeValue(forKey: bookId)
        finish(run)
    }

    private func finish(_ run: DownloadRun) {
        run.subscribers.values.forEach { $0.finish() }
    }

    private func inactiveProgressStream(bookId: String) -> AsyncStream<DownloadProgress> {
        AsyncStream { continuation in
            continuation.yield(DownloadProgress(
                bookId: bookId,
                phase: .failed(DownloadError.inactive.localizedDescription),
                fractionCompleted: 0
            ))
            continuation.finish()
        }
    }

    // MARK: - Verified inventory

    /// What this book's download can actually deliver right now.
    ///
    /// A record left `.downloading` by an app kill has no transfer behind it, so
    /// it reports `interrupted` — resumable, never a row stuck at "Downloading…".
    ///
    /// A live run is checked BEFORE the durable record, because the record is
    /// only opened once the manifest request returns: for the whole wifi-check
    /// and manifest round trip a running transfer has nothing durable behind it,
    /// and a screen re-reading state in that window must not be told the book is
    /// not downloading.
    public func downloadAvailability(bookId: String, userId: String) async -> DownloadAvailability {
        guard lifecycleState == .active else { return .notDownloaded }
        let bg = BackgroundStore(modelContainer: container)
        let reconciled = try? await bg.reconcileDownload(
            bookId: bookId, userId: userId, fileStore: fileStore
        )

        // A run that already published its outcome is not in progress; its
        // durable record carries the truth and is read below.
        if let live = runs[bookId], !live.isTerminal {
            guard let last = live.lastProgress else { return .queued }
            if case .queued = last.phase { return .queued }
            return .inProgress(fraction: last.fractionCompleted)
        }

        guard let record = reconciled ?? nil else { return .notDownloaded }

        switch record.status {
        case .downloaded:
            return .downloaded
        case .downloading:
            return .interrupted(fraction: record.fraction)
        case .failed:
            return .failed(
                message: record.errorMessage ?? DownloadIntegrity.missingFilesMessage,
                fraction: record.fraction
            )
        case .idle:
            return record.fraction > 0 ? .interrupted(fraction: record.fraction) : .notDownloaded
        }
    }

    // MARK: - DownloadInfoProviding
    //
    // The read-only half — what this account holds and how many bytes it is —
    // lives in `DownloadManager+Reporting.swift`.

    public func deleteBookDownload(bookId: String, userId: String) async throws {
        guard lifecycleState == .active else { throw DownloadError.inactive }
        let ticket = try workPermit.begin()
        if let run = runs.removeValue(forKey: bookId) {
            run.task?.cancel()
            // Never wait on the run this call is executing inside: that is a
            // task awaiting its own completion, which never returns. See
            // ``DownloadRunContext``. Cancellation has already been delivered,
            // so the run winds down on its own.
            if DownloadRunContext.executingRunBookId != bookId {
                await run.task?.value
            }
            finish(run)
        }
        let bg = BackgroundStore(modelContainer: container)
        let segmentIds = try await bg.segmentIds(bookId: bookId, userId: userId)
        // The download record is what makes this book's chapters, quizzes and
        // manifest a download's footprint. Without one there is no download, and
        // the cached chapters belong to the reader — reading a book online is
        // not a download, and removing one must not empty that cache.
        let ownsCachedPayload = try await bg.hasDownloadRecord(bookId: bookId, userId: userId)
        await beforeDeleteCommit?()
        try workPermit.commit(ticket) {
            guard lifecycleState == .active else { throw DownloadError.inactive }
            deleteCommitObserver?()
            for segmentID in segmentIds {
                try? fileStore.remove(
                    named: CachedDownloadedSegment.fileStoreKey(segmentId: segmentID)
                )
            }
            // The offline-playback plan records go with the audio they describe,
            // unconditionally: nothing but this manager ever writes them, so —
            // like the segment files above — they are this download's footprint
            // whether or not a durable record survived. Enumerated from the
            // directory so an interrupted run's leftovers are reclaimed too.
            DownloadedAudioPlanFile.removeAll(bookId: bookId, in: fileStore)
            try deleteBookDownloadRecords(
                bookId: bookId, userId: userId, reclaimingCachedPayload: ownsCachedPayload
            )
        }
    }

    /// Deletes every download this account holds — including interrupted and
    /// failed ones, whose bytes are on the device just as much as a finished
    /// download's and would otherwise never be reclaimable from any surface.
    public func deleteAllBookDownloads(userId: String) async throws {
        guard lifecycleState == .active else { throw DownloadError.inactive }
        let bg = BackgroundStore(modelContainer: container)
        let bookIds = (try? await bg.allDownloadBookIds(userId: userId)) ?? []
        for bookId in bookIds {
            try? await deleteBookDownload(bookId: bookId, userId: userId)
        }
    }

    /// Removes this book's download rows.
    ///
    /// `reclaimingCachedPayload` is false when no download record exists: the
    /// audio segments are still this manager's (nothing else writes them), but
    /// the chapters, quizzes and manifest are then the reader's online cache
    /// and are left alone.
    private func deleteBookDownloadRecords(
        bookId: String,
        userId: String,
        reclaimingCachedPayload: Bool
    ) throws {
        let context = ModelContext(container)
        do {
            let uid = userId
            let bid = bookId
            try context.delete(
                model: CachedDownloadedSegment.self,
                where: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
            if reclaimingCachedPayload {
                // The chapter payloads are what the byte total counted alongside
                // the audio files; leaving them behind would make "deleted"
                // reclaim less than the screen said it would.
                try context.delete(
                    model: CachedChapter.self,
                    where: #Predicate { $0.bookId == bid && $0.userId == uid }
                )
                // The quiz and manifest payloads this download wrote are counted
                // in the same total, and nothing else can ever reach them once
                // the record is gone. A quiz the reader has answered is exempt:
                // those choices are user work, not the download's cached copy.
                let reclaimableQuiz = DownloadPayload.reclaimableQuizStatusRaw
                try context.delete(
                    model: CachedQuizState.self,
                    where: #Predicate {
                        $0.bookId == bid && $0.userId == uid && $0.statusRaw == reclaimableQuiz
                    }
                )
                let manifestRowID = CachedManifest.makeRowId(userId: userId, bookId: bookId)
                try context.delete(
                    model: CachedManifest.self,
                    where: #Predicate { $0.rowId == manifestRowID }
                )
            }
            let rowID = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
            let descriptor = FetchDescriptor<CachedBookDownload>(
                predicate: #Predicate { $0.rowId == rowID }
            )
            if let record = try context.fetch(descriptor).first {
                context.delete(record)
            }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    // MARK: - Storage accounting + eviction

    /// Enforces the storage cap by evicting the oldest settled downloads (LRU).
    ///
    /// Only downloads with no run of their own are candidates. Deleting a
    /// download waits for that book's run to wind down, and this pass runs
    /// INSIDE the run whose completion triggered it: evicting a book that still
    /// owns a run would make one transfer wait on another — on itself, for the
    /// book that just finished — and neither would ever return. The rule is
    /// therefore structural rather than a special case for the current book.
    ///
    /// The book the user just downloaded is consequently not erased in the same
    /// breath it was reported complete; a later pass, once its run is gone, can
    /// evict it like any other. A cap smaller than a single book leaves that one
    /// book over the cap.
    public func enforceStorageCap(userId: String) async {
        guard lifecycleState == .active else { return }
        guard let limitBytes = await MainActor.run(body: { preferences.downloadStorageLimitBytes })
        else { return }
        let inventory = await verifiedInventory(userId: userId)
        var remaining = inventory.reduce(Int64(0)) { $0 + $1.totalBytes }
        guard remaining > limitBytes else { return }
        let evictable = inventory
            .filter { $0.status == .downloaded && runs[$0.bookId] == nil }
            .sorted { ($0.completedAt ?? .distantPast) < ($1.completedAt ?? .distantPast) }
        for download in evictable {
            guard remaining > limitBytes else { break }
            let freed = download.totalBytes
            try? await deleteBookDownload(bookId: download.bookId, userId: userId)
            remaining -= freed
            logger.info("Evicted \(download.bookId) (\(freed) bytes) — cap enforcement")
        }
    }
}

// MARK: - Download errors

public enum DownloadError: LocalizedError, Sendable {
    case wifiRequired
    case inactive
    case incomplete
    /// The plan named audio with no source object, so nothing stored for it
    /// could be shown to be that chapter's. Refused rather than filed under a
    /// name that identifies nothing (see ``DownloadedSegmentIdentity``).
    case unidentifiableAudio

    public var errorDescription: String? {
        switch self {
        case .wifiRequired:
            return "Download over Wi-Fi required. Connect to Wi-Fi or disable the Wi-Fi-only setting."
        case .inactive:
            return "Downloads are unavailable for this session."
        case .incomplete:
            return "This book did not finish downloading. Tap to resume where it stopped."
        case .unidentifiableAudio:
            return "Some of this book's audio could not be identified, so it was not saved for offline use."
        }
    }
}
