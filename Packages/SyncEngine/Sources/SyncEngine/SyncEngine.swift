import Foundation
import Network
import SwiftData
import CoreKit
import Networking
import Persistence
import os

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
/// - Drain every ``PendingMutation`` entry IN ORDER on reconnect, app foreground,
///   or BGAppRefresh. A pass that leaves drainable rows starts the next one by
///   itself after a bounded backoff (`SyncEngine+Retrigger.swift`).
/// - Accept server truth for gating fields: the client NEVER pushes unlocks or
///   completions; it pushes cursor, notes, highlights, grades, and sessions and
///   PULLS gating truth from the server.
/// - Never replay a quiz: a quiz taken offline stays durable in
///   ``CachedQuizState`` and is resubmitted explicitly by the reader.
/// - Expose observable ``SyncStatus`` for the Settings sync section.
///
/// Start the engine after authentication by calling ``start(userId:)``.
/// Stop it on sign-out with ``stop()``.
public actor SyncEngine {

    // MARK: - Public interface

    /// Observable status for the Settings sync section.
    ///
    /// Updated on `@MainActor` by the drain loop; bind directly in SwiftUI.
    public nonisolated let status: SyncStatus

    // MARK: - Dependencies

    let apiClient: any APIClientProtocol
    let store: SyncStore
    /// Every dispatch retry wait and the per-snapshot deadline run on this clock.
    let clock: any Clock<Duration>

    // MARK: - State

    /// The closed code of the pause that ended the current pass (auth or local auth).
    var pauseCode: MutationFailureCode = .authentication

    /// The current drain task, if any.
    private var drainTask: Task<Void, Never>?
    private var drainTaskID: UUID?

    /// The network-monitor task that fires ``triggerDrain(userId:)`` on path changes.
    private var monitorTask: Task<Void, Never>?
    private var monitorTaskID: UUID?

    /// Invalidates callbacks from an earlier start/stop lifecycle.
    var lifecycleID = UUID()

    /// `false` while stopped or while a replacement lifecycle is joining old work.
    var acceptsDrainTriggers = true

    /// The armed wait for the next pass (`SyncEngine+Retrigger.swift`).
    var retriggerTask: Task<Void, Never>?
    var retriggerTaskID: UUID?

    /// Consecutive passes that left drainable rows; picks the next wait.
    var failedPassStreak = 0

    /// Whether the last path update had a route. Assumed until a monitor says
    /// otherwise. Without one a wait would only spend attempts, so none is armed
    /// and the path's return starts the next pass.
    var hasNetworkPath = true

    let logger = Logger(subsystem: "com.chapterflow.ios", category: "SyncEngine")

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

        await cancelAndJoinRetrigger()
        await cancelAndJoinMonitor()
        await cancelAndJoinDrain()

        guard self.lifecycleID == lifecycleID else { return }
        failedPassStreak = 0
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

        await cancelAndJoinRetrigger()
        await monitor?.value
        await drain?.value

        if let monitorID {
            finishMonitor(id: monitorID)
        }
        if let drainID {
            finishDrain(id: drainID)
        }
    }

    // MARK: - Quarantine visibility

    /// The number of quarantined (terminal, held) mutations for a user; `nil` when
    /// the journal cannot be read: unknown, never zero.
    ///
    /// These rows are never deleted and never retried automatically. The Settings
    /// surface reads ``SyncStatus/quarantinedCount``, which each pass publishes.
    public func quarantinedMutationCount(userId: String) async -> Int? {
        try? await store.countQuarantinedMutations(userId: userId)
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

    func triggerDrain(userId: String, lifecycleID: UUID) {
        guard acceptsDrainTriggers,
              self.lifecycleID == lifecycleID,
              drainTask == nil else { return }

        cancelRetrigger()
        let taskID = UUID()
        drainTaskID = taskID
        drainTask = Task { [weak self] in
            guard let self else { return }
            let end = await self.drain(userId: userId)
            await self.finishDrain(id: taskID)
            await self.passEnded(end, userId: userId, lifecycleID: lifecycleID)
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
            for await path in Self.networkPathStream(monitor: monitor) {
                guard !Task.isCancelled else { break }
                await self?.networkPathChanged(
                    isSatisfied: path.status == .satisfied, userId: userId, lifecycleID: lifecycleID
                )
            }
            await self?.finishMonitor(id: taskID)
        }
    }

    /// A route coming back starts a pass. A route going away cancels the armed
    /// wait: the pass that wait would start could only fail and spend attempts.
    func networkPathChanged(isSatisfied: Bool, userId: String, lifecycleID: UUID) {
        hasNetworkPath = isSatisfied
        if isSatisfied {
            triggerDrain(userId: userId, lifecycleID: lifecycleID)
        } else {
            cancelRetrigger()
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
}
