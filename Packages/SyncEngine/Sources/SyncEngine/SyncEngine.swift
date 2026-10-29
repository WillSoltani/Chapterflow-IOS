import Foundation
import Network
import SwiftData
import CoreKit
import Networking
import Persistence
import os

enum MutationFailureCode: String, Sendable, Equatable {
    case authentication = "sync.failure.authentication"
    case verifierUnavailable = "sync.failure.verifier_unavailable"
    case rateLimited = "sync.failure.rate_limited"
    case forbidden = "sync.failure.forbidden"
    case offline = "sync.failure.offline"
    case invalidInput = "sync.failure.invalid_input"
    case notFound = "sync.failure.not_found"
    case server = "sync.failure.server"
    case responseDecoding = "sync.failure.response_decoding"
    /// The sign-in saved on this device could not produce a token (DEGRADED).
    case localAuthUnavailable = "sync.failure.local_auth_unavailable"
    /// One row's dispatch outlived ``SyncEngine/snapshotDispatchDeadline`` (CLAMP).
    case deadlineExceeded = "sync.failure.deadline_exceeded"
    case unknown = "sync.failure.unknown"

    init(error: Error) {
        if error is SnapshotDispatchDeadlineExceeded {
            self = .deadlineExceeded
            return
        }
        guard let appError = error as? AppError else {
            self = .unknown
            return
        }
        switch appError {
        case .unauthenticated, .reauthRequired:
            self = .authentication
        case .verifierUnavailable:
            self = .verifierUnavailable
        case .rateLimited:
            self = .rateLimited
        case .forbidden:
            self = .forbidden
        case .offline:
            self = .offline
        case .invalidInput:
            self = .invalidInput
        case .notFound:
            self = .notFound
        case .server(_, _, _, .forbidden?):
            // A typed 403 (`chapter_locked`, …) was `.forbidden` before W2-AI-ASK.
            self = .forbidden
        case .server where appError.isLocalAuthUnavailable:
            self = .localAuthUnavailable
        case .server:
            self = .server
        case .decoding:
            self = .responseDecoding
        }
    }
}

// MARK: - Dispatch outcome vocabulary
//
// `DispatchOutcomeClass` (WP-SYNC-03 / AMEND-SYNC-03) is defined in Packages/
// Persistence. It moved there when outcomes became durable: this engine RECORDS
// what the server said (``MutationOutcomeLedger``) and the feature that owns the
// work reads it back, and those two packages do not import each other. One
// vocabulary, written and read verbatim.

// MARK: - SyncEngine

/// Drains the offline write outbox when connectivity is restored.
///
/// **Responsibilities:**
/// - Drain ``PendingMutation`` entries IN ORDER on reconnect, app foreground,
///   or BGAppRefresh, with exponential backoff retry.
/// - Accept server truth for gating fields: the client NEVER pushes unlocks or
///   completions; it pushes cursor, notes, highlights, grades, and sessions and
///   PULLS gating truth from the server.
/// - Idempotent quiz replay: a quiz taken offline stays "pending grading" until
///   its submit returns an authoritative applied outcome.
/// - Expose observable ``SyncStatus`` for a subtle UI indicator.
///
/// Start the engine after authentication by calling ``start(userId:)``.
/// Stop it on sign-out with ``stop()``.
public actor SyncEngine {

    // MARK: - Public interface

    /// Observable status for the sync-status UI indicator.
    ///
    /// Updated on `@MainActor` by the drain loop; bind directly in SwiftUI.
    public nonisolated let status: SyncStatus

    // MARK: - Dependencies

    let apiClient: any APIClientProtocol
    let store: SyncStore
    /// Every dispatch retry wait and the per-snapshot deadline run on this clock.
    let clock: any Clock<Duration>

    // MARK: - State

    /// In-memory ownership of quiz session IDs within a single drain pass.
    /// The same row may retry; a distinct row with the same key is ambiguous.
    var activeQuizSessionOwners: [String: String] = [:]

    /// The closed code of the pause that ended the current pass (auth or local auth).
    var pauseCode: MutationFailureCode = .authentication

    /// The current drain task, if any.
    private var drainTask: Task<Void, Never>?
    private var drainTaskID: UUID?

    /// The network-monitor task that fires ``triggerDrain(userId:)`` on path changes.
    private var monitorTask: Task<Void, Never>?
    private var monitorTaskID: UUID?

    /// Invalidates callbacks from an earlier start/stop lifecycle.
    private var lifecycleID = UUID()

    /// `false` while stopped or while a replacement lifecycle is joining old work.
    private var acceptsDrainTriggers = true

    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "SyncEngine")

    // MARK: - Init

    public init(
        apiClient: any APIClientProtocol,
        container: ModelContainer,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.apiClient = apiClient
        self.store = SyncStore(modelContainer: container)
        self.status = SyncStatus()
        self.clock = clock
    }

    // MARK: - Lifecycle

    /// Starts the sync engine for the given user.
    ///
    /// Begins monitoring network connectivity and triggers an initial drain
    /// in case mutations accumulated while offline.
    public func start(userId: String) async {
        let lifecycleID = UUID()
        self.lifecycleID = lifecycleID
        acceptsDrainTriggers = false

        await cancelAndJoinMonitor()
        await cancelAndJoinDrain()

        guard self.lifecycleID == lifecycleID else { return }
        acceptsDrainTriggers = true
        startNetworkMonitor(userId: userId, lifecycleID: lifecycleID)
        // Trigger an eager drain in case mutations accumulated while offline.
        triggerDrain(userId: userId, lifecycleID: lifecycleID)
    }

    /// Stops the sync engine (call on sign-out or app termination).
    ///
    /// Cancellation is followed by a join so a resumed account scope cannot
    /// overlap an earlier drain or network monitor.
    public func stop() async {
        let lifecycleID = UUID()
        self.lifecycleID = lifecycleID
        acceptsDrainTriggers = false

        let monitor = monitorTask
        let monitorID = monitorTaskID
        let drain = drainTask
        let drainID = drainTaskID
        monitor?.cancel()
        drain?.cancel()

        await monitor?.value
        await drain?.value

        if let monitorID {
            finishMonitor(id: monitorID)
        }
        if let drainID {
            finishDrain(id: drainID)
        }
        if self.lifecycleID == lifecycleID {
            activeQuizSessionOwners.removeAll()
        }
    }

    // MARK: - Quarantine visibility

    /// The number of quarantined (terminal, held) mutations for a user.
    ///
    /// These rows are never deleted and never retried automatically; exposing the
    /// count lets the UI/API surface that writes are held rather than vanishing.
    public func quarantinedMutationCount(userId: String) async -> Int {
        (try? await store.countQuarantinedMutations(userId: userId)) ?? 0
    }

    /// The one unsaved-writes count the Notebook renders for `userId`: that
    /// account's notebook-family rows (highlight, note, bookmark, capture and
    /// Ask-note writes, notebook deletes, and the Notebook's saved toggles) that
    /// are quarantined or failed.
    /// Throws when the journal cannot be read: unknown, never zero.
    public func notebookUnsavedWriteCount(userId: String) async throws -> Int {
        try await store.countNotebookFamilyUnsaved(userId: userId)
    }

    /// How many of those rows a retry could land: failed rows, and rows held at
    /// the retry ceiling. The Notebook offers Try Again only when this is > 0.
    public func notebookRetryableWriteCount(userId: String) async throws -> Int {
        try await store.countNotebookFamilyRetryable(userId: userId)
    }

    /// The Notebook's Try Again: re-arms every notebook-family row a retry could
    /// land (``notebookRetryableWriteCount(userId:)``) and hands them to the
    /// next pass (``drainPendingWork(userId:)``). This engine stays the only
    /// dispatcher; the rows keep their `mutationId`.
    public func retryNotebookWrites(userId: String) async {
        guard acceptsDrainTriggers else { return }
        do {
            try await store.rearmNotebookFamilyForRetry(userId: userId)
        } catch {
            logger.error("SyncEngine: could not re-arm notebook writes for retry")
        }
        await drainPendingWork(userId: userId)
    }

    /// The attempts after which a failing row is held instead of retried (the
    /// terminal-error policy every journaled write follows).
    public static var terminalRetryCeiling: Int { SyncStore.defaultTerminalRetryCeiling }

    // MARK: - Drain trigger

    /// Schedules a drain pass if one is not already running.
    ///
    /// Idempotent: calling while a drain is in progress is a no-op.
    /// The engine serialises drain passes — a new pass starts only after the
    /// previous one completes (or is cancelled).
    public func triggerDrain(userId: String) {
        triggerDrain(userId: userId, lifecycleID: lifecycleID)
    }

    /// Cancels any in-flight drain and performs a full drain pass to completion.
    ///
    /// Unlike ``triggerDrain(userId:)`` (which returns immediately), this method
    /// awaits the drain loop. Use it from BGTask handlers so the task is marked
    /// complete only when the outbox is truly empty.
    public func drainAndWait(userId: String) async {
        let lifecycleID = lifecycleID
        guard acceptsDrainTriggers else { return }

        await cancelAndJoinDrain()

        guard acceptsDrainTriggers,
              self.lifecycleID == lifecycleID,
              !Task.isCancelled else { return }
        triggerDrain(userId: userId, lifecycleID: lifecycleID)
        guard let drainTask else { return }

        await withTaskCancellationHandler {
            await drainTask.value
        } onCancel: {
            drainTask.cancel()
        }
    }

    /// Hands durable work to the engine and waits for the pass that carries it.
    ///
    /// For a feature that OWNS durable user work but must not dispatch it: it
    /// journals the row, calls this, and reads the journal back to learn what
    /// happened. ``PendingMutation`` has exactly one dispatcher — this engine —
    /// so a feature that also POSTed its own rows would race this drain and
    /// double-apply them.
    ///
    /// Unlike ``drainAndWait(userId:)`` this NEVER cancels a pass that is already
    /// running: a request already on the wire is left to finish, so a row can
    /// never be replayed after its POST may already have been applied. A pass
    /// already in flight may have snapshotted the journal before the caller's row
    /// was written, so that pass is joined first and a fresh one then started.
    public func drainPendingWork(userId: String) async {
        guard acceptsDrainTriggers else { return }
        if drainTask != nil {
            await waitForCurrentDrain()
        }
        guard acceptsDrainTriggers, !Task.isCancelled else { return }
        triggerDrain(userId: userId, lifecycleID: lifecycleID)
        await waitForCurrentDrain()
    }

    private func triggerDrain(userId: String, lifecycleID: UUID) {
        guard acceptsDrainTriggers,
              self.lifecycleID == lifecycleID,
              drainTask == nil else { return }

        let taskID = UUID()
        drainTaskID = taskID
        drainTask = Task { [weak self] in
            guard let self else { return }
            await self.drain(userId: userId)
            await self.finishDrain(id: taskID)
        }
    }

    private func cancelAndJoinDrain() async {
        guard let drainTask else { return }
        let taskID = drainTaskID
        drainTask.cancel()
        await drainTask.value
        if let taskID {
            finishDrain(id: taskID)
        }
    }

    private func finishDrain(id: UUID) {
        guard drainTaskID == id else { return }
        drainTask = nil
        drainTaskID = nil
        // Reset local duplicate ownership so the next drain pass starts fresh.
        activeQuizSessionOwners.removeAll()
    }

    /// Waits for the currently tracked drain without changing its lifecycle.
    /// Internal so deterministic tests can prove teardown/resume ordering.
    func waitForCurrentDrain() async {
        let drainTask = drainTask
        await drainTask?.value
    }

    // MARK: - Network monitoring

    private func startNetworkMonitor(userId: String, lifecycleID: UUID) {
        let monitor = NWPathMonitor()
        let taskID = UUID()
        monitorTaskID = taskID
        monitorTask = Task { [weak self] in
            for await path in Self.networkPathStream(monitor: monitor) where path.status == .satisfied {
                guard !Task.isCancelled else { break }
                await self?.triggerDrain(userId: userId, lifecycleID: lifecycleID)
            }
            await self?.finishMonitor(id: taskID)
        }
    }

    private func cancelAndJoinMonitor() async {
        guard let monitorTask else { return }
        let taskID = monitorTaskID
        monitorTask.cancel()
        await monitorTask.value
        if let taskID {
            finishMonitor(id: taskID)
        }
    }

    private func finishMonitor(id: UUID) {
        guard monitorTaskID == id else { return }
        monitorTask = nil
        monitorTaskID = nil
    }

    /// Wraps `NWPathMonitor` in an `AsyncStream` so we can use `for await`.
    private static func networkPathStream(monitor: NWPathMonitor) -> AsyncStream<NWPath> {
        AsyncStream { continuation in
            monitor.pathUpdateHandler = { path in continuation.yield(path) }
            monitor.start(queue: DispatchQueue(label: "com.chapterflow.sync.monitor"))
            continuation.onTermination = { _ in monitor.cancel() }
        }
    }

    // MARK: - Drain loop

    private func drain(userId: String) async {
        let snapshots: [SyncMutationSnapshot]
        do {
            try Task.checkCancellation()
            snapshots = try await store.fetchPendingMutations(userId: userId)
            try Task.checkCancellation()
        } catch is CancellationError {
            return
        } catch {
            let failureCode = MutationFailureCode(error: error)
            logger.error(
                "SyncEngine: failed to fetch pending mutations: \(failureCode.rawValue, privacy: .public)"
            )
            await updateStatus(phase: .error, pendingCount: 0, error: failureCode.rawValue)
            return
        }

        let retainedCount = (try? await store.countPendingMutations(userId: userId))
            ?? snapshots.count
        guard !Task.isCancelled else { return }
        guard !snapshots.isEmpty else {
            let phase: SyncPhase = retainedCount == 0 ? .idle : .error
            await updateStatus(phase: phase, pendingCount: retainedCount)
            return
        }

        let total = snapshots.count
        await updateStatus(phase: .syncing, pendingCount: retainedCount)
        logger.info("SyncEngine: draining \(total) mutation(s)")

        // Causal ordering: mutations that share a stream key (same account + same
        // entity/book scope) are causally dependent. Once an earlier mutation in a
        // stream does not apply, every later mutation in that same stream is held
        // — never dispatched out of order. Independent streams keep draining.
        var remaining = retainedCount
        var blockedStreams: Set<String> = []
        drainLoop: for snapshot in snapshots {
            guard !Task.isCancelled else { return }

            let streamKey = snapshot.streamKey
            if blockedStreams.contains(streamKey) {
                // A causal predecessor in this stream did not apply. Leave the
                // dependent row durable and untouched (no inflight, no dispatch).
                logger.info("SyncEngine: holding a dependent mutation behind a blocked stream")
                continue
            }

            let classification: DispatchOutcomeClass
            do {
                classification = try await processSnapshot(snapshot)
            } catch is CancellationError {
                return
            } catch {
                // processSnapshot only rethrows cancellation; any other error is a
                // conservative hold so nothing is lost or dispatched out of order.
                blockedStreams.insert(streamKey)
                continue
            }

            switch classification {
            case .applied, .alreadyApplied:
                remaining -= 1
                await updateStatus(phase: .syncing, pendingCount: remaining)
                logger.info("SyncEngine: applied mutation")
            case .authPause:
                // Pause the whole drain until the sign-in works again.
                logger.warning("SyncEngine: auth failure during drain, pausing")
                blockedStreams.insert(streamKey)
                await updateStatus(
                    phase: .error,
                    pendingCount: remaining,
                    error: pauseCode.rawValue
                )
                break drainLoop
            case .retryable, .terminal, .quarantined:
                // Held (failed or quarantined). Block later dependents in this stream.
                blockedStreams.insert(streamKey)
            }
        }

        await publishFinalDrainStatus(userId: userId, fallbackCount: remaining)
    }

    /// Dispatches a single mutation and resolves its journal effect, returning the
    /// explicit outcome class. Only cancellation is rethrown; all failure classes
    /// are recorded durably here and reported via the return value.
    private func processSnapshot(_ snapshot: SyncMutationSnapshot) async throws -> DispatchOutcomeClass {
        // Best-effort inflight marking so a rapid retrigger does not double-drain.
        do {
            try Task.checkCancellation()
            try await store.markInflight(mutationId: snapshot.mutationId)
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("SyncEngine: could not mark mutation inflight")
        }

        do {
            try Task.checkCancellation()
            let outcome = try await dispatchWithinDeadline(snapshot)
            try Task.checkCancellation()
            try await resolveDispatchOutcome(outcome, for: snapshot)
            try Task.checkCancellation()
            switch outcome {
            case .applied: return .applied
            case .alreadyApplied: return .alreadyApplied
            case .quarantined: return .quarantined
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AppError where error.isAuthenticationFailure || error.isLocalAuthUnavailable {
            // A pause, not a failed attempt (WRITE401 Invariant 11, DEGRADED
            // Invariant 12): the row keeps its attempt budget however many passes
            // pause on it, and the drain still stops here.
            pauseCode = MutationFailureCode(error: error)
            logger.warning("SyncEngine: mutation paused: \(self.pauseCode.rawValue, privacy: .public)")
            await recordPause(snapshot: snapshot, code: pauseCode)
            return .authPause
        } catch {
            let didQuarantine = await recordFailure(snapshot: snapshot, error: error)
            return didQuarantine ? .terminal : .retryable
        }
    }

    private func publishFinalDrainStatus(userId: String, fallbackCount: Int) async {
        guard !Task.isCancelled else { return }
        let finalCount = (try? await store.countPendingMutations(userId: userId)) ?? fallbackCount
        let quarantinedCount = (try? await store.countQuarantinedMutations(userId: userId)) ?? 0
        guard !Task.isCancelled else { return }
        let finalPhase: SyncPhase = finalCount == 0 ? .idle : .error
        await updateStatus(
            phase: finalPhase,
            pendingCount: finalCount,
            quarantinedCount: quarantinedCount
        )

        if finalCount == 0 {
            let now = Date()
            await MainActor.run { status.lastSyncedDate = now }
            logger.info("SyncEngine: drain complete — outbox empty")
        } else {
            logger.warning("SyncEngine: drain finished with \(finalCount) unsynced mutation(s)")
        }
    }

    // MARK: - Failure handling

    @discardableResult
    func resolveDispatchOutcome(
        _ outcome: MutationDispatchOutcome,
        for snapshot: SyncMutationSnapshot
    ) async throws -> Bool {
        try Task.checkCancellation()
        switch outcome {
        case .applied, .alreadyApplied:
            // The acknowledgement is written down HERE, by the party that
            // received it, in the same save that removes the row. Once the row is
            // gone nothing else can testify that the server took this work, and a
            // reader that inferred it from the row's absence could not tell an
            // acknowledgement from a quarantine.
            return try await store.deleteMutation(
                mutationId: snapshot.mutationId,
                outcome: outcome == .alreadyApplied ? .alreadyApplied : .applied,
                subjectId: snapshot.acknowledgementSubject
            )
        case .quarantined(let reason):
            try await store.markQuarantined(
                mutationId: snapshot.mutationId,
                reason: reason,
                subjectId: snapshot.acknowledgementSubject
            )
            logger.warning(
                "SyncEngine: quarantined mutation: \(reason.safeCode, privacy: .public)"
            )
            return false
        }
    }

    /// Records a durable failure under the terminal-error policy.
    /// - Returns: `true` when the row crossed the terminal retry ceiling and was
    ///   moved to quarantine (held, counted, no longer retried).
    @discardableResult
    private func recordFailure(snapshot: SyncMutationSnapshot, error: Error) async -> Bool {
        guard !(error is CancellationError), !Task.isCancelled else { return false }
        let failureCode = MutationFailureCode(error: error)
        logger.error(
            "SyncEngine: mutation failed: \(failureCode.rawValue, privacy: .public)"
        )
        do {
            try Task.checkCancellation()
            return try await store.markFailed(
                mutationId: snapshot.mutationId,
                failureCode: failureCode,
                subjectId: snapshot.acknowledgementSubject
            )
        } catch is CancellationError {
            return false
        } catch {
            logger.error("SyncEngine: could not record mutation failure")
            return false
        }
    }

    // MARK: - Status update

    private func updateStatus(
        phase: SyncPhase,
        pendingCount: Int,
        error: String? = nil,
        quarantinedCount: Int? = nil
    ) async {
        let p = phase; let c = pendingCount; let e = error; let q = quarantinedCount
        await MainActor.run {
            status.phase = p
            status.pendingCount = c
            status.lastError = e
            if let q { status.quarantinedCount = q }
        }
    }
}
