import Foundation

// MARK: - Work gate (CL-077)

/// The device conditions that decide whether proactive background work may run.
public struct BackgroundWorkConditions: Sendable, Equatable {
    public var isLowPowerModeEnabled: Bool
    /// The user turned Background App Refresh off for this app.
    public var isBackgroundRefreshDenied: Bool

    public init(isLowPowerModeEnabled: Bool, isBackgroundRefreshDenied: Bool) {
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.isBackgroundRefreshDenied = isBackgroundRefreshDenied
    }

    /// Whether work nobody asked for right now may run.
    public var permitsProactiveWork: Bool {
        !isLowPowerModeEnabled && !isBackgroundRefreshDenied
    }
}

/// The refresh and processing work, each coalesced to one running task, and the
/// gate between them. Platform-neutral so the gate is exercised by `swift test`
/// on macOS; ``BackgroundSyncCoordinator`` adds `BGTaskScheduler` on iOS.
///
/// **Foreground refresh is never gated.** It carries the user's own queued
/// writes, and the user is looking at the app: Low Power Mode and Background App
/// Refresh govern background work, not this. Only proactive work stays gated.
@MainActor
public final class BackgroundWorkLanes {
    private let conditions: @MainActor () -> BackgroundWorkConditions
    private let onRefreshWork: @Sendable () async -> Void
    private let onProcessingWork: @Sendable () async -> Void

    private var refreshHandle: Task<Void, Never>?
    private var processingHandle: Task<Void, Never>?
    private var refreshOperationID: UUID?
    private var processingOperationID: UUID?

    public init(
        conditions: @escaping @MainActor () -> BackgroundWorkConditions,
        onRefreshWork: @escaping @Sendable () async -> Void,
        onProcessingWork: @escaping @Sendable () async -> Void
    ) {
        self.conditions = conditions
        self.onRefreshWork = onRefreshWork
        self.onProcessingWork = onProcessingWork
    }

    /// Whether proactive work may run under the current conditions.
    public var permitsProactiveWork: Bool { conditions().permitsProactiveWork }

    /// Runs the refresh work for a foreground activation, whatever the device
    /// conditions. Replaces any refresh already running.
    @discardableResult
    public func startForegroundRefresh() -> Task<Void, Never> {
        startRefresh {}
    }

    /// Runs the refresh work, replacing any refresh already running. `completion`
    /// runs once the work returns, cancelled or not.
    @discardableResult
    public func startRefresh(completion: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        refreshHandle?.cancel()
        let work = onRefreshWork
        let operationID = UUID()
        refreshOperationID = operationID
        let handle = Task { [weak self] in
            await work()
            await completion()
            self?.finishRefresh(operationID: operationID)
        }
        refreshHandle = handle
        return handle
    }

    /// Runs the processing work unless the gate refuses it.
    ///
    /// - Returns: the running task, or `nil` when the conditions refuse it.
    @discardableResult
    public func startProcessing(completion: @escaping @Sendable () async -> Void = {}) -> Task<Void, Never>? {
        guard permitsProactiveWork else { return nil }
        processingHandle?.cancel()
        let work = onProcessingWork
        let operationID = UUID()
        processingOperationID = operationID
        let handle = Task { [weak self] in
            await work()
            await completion()
            self?.finishProcessing(operationID: operationID)
        }
        processingHandle = handle
        return handle
    }

    /// Cancels and joins every retained task. Both handles are detached before
    /// suspension so a re-entrant call cannot mistake old work for new.
    public func cancelActiveWork() async {
        let refresh = refreshHandle
        let processing = processingHandle
        refreshHandle = nil
        processingHandle = nil
        refreshOperationID = nil
        processingOperationID = nil

        refresh?.cancel()
        processing?.cancel()
        await refresh?.value
        await processing?.value
    }

    /// How many tasks are retained. Teardown evidence for tests.
    public var activeWorkCount: Int {
        (refreshHandle == nil ? 0 : 1) + (processingHandle == nil ? 0 : 1)
    }

    private func finishRefresh(operationID: UUID) {
        guard refreshOperationID == operationID else { return }
        refreshOperationID = nil
        refreshHandle = nil
    }

    private func finishProcessing(operationID: UUID) {
        guard processingOperationID == operationID else { return }
        processingOperationID = nil
        processingHandle = nil
    }
}

#if os(iOS)
import BackgroundTasks
import UIKit
import os

// MARK: - BGTask sendable wrappers

// BGAppRefreshTask and BGProcessingTask are ObjC classes whose mutation points
// (setTaskCompleted, expirationHandler) are thread-safe by design.  Wrapping them
// in a private @unchecked Sendable box lets us cross the actor boundary without
// adding a retroactive conformance that might conflict with AuthKit's own extension.
// concurrency-invariant: the box stores an immutable `let task`; the wrapped
// system task's own mutation points are thread-safe, so the box adds no
// unsynchronized shared state of its own.
private final class AppRefreshTaskBox: @unchecked Sendable {
    let task: BGAppRefreshTask
    init(_ task: BGAppRefreshTask) { self.task = task }
}

// concurrency-invariant: immutable `let task`; see AppRefreshTaskBox above.
private final class ProcessingTaskBox: @unchecked Sendable {
    let task: BGProcessingTask
    init(_ task: BGProcessingTask) { self.task = task }
}

// MARK: - BackgroundSyncCoordinator

/// Wires ``SyncEngine`` and ``DownloadManager`` into `BGTaskScheduler`.
///
/// Lives in `CoreKit` so it is independent of feature packages. All actual work
/// is injected as `@Sendable` closures, keeping this class free of LibraryFeature
/// or SyncEngine imports.
///
/// **Lifecycle:**
/// 1. Create in `AppModel.init()`.
/// 2. Call ``registerBackgroundTasks()`` immediately (before the app finishes launching).
/// 3. Call ``scheduleBackgroundTasks()`` each time the scene enters `.background`.
/// 4. Call ``triggerForegroundSync()`` each time the scene becomes `.active`.
///
/// **Work gating (``BackgroundWorkLanes``):**
/// A foreground activation always runs the refresh work, so the user's queued
/// writes drain in Low Power Mode and with Background App Refresh off. Background
/// deliveries, and proactive processing above all, are suppressed under either
/// condition.
@MainActor
public final class BackgroundSyncCoordinator {

    // MARK: - BG task identifiers

    /// Identifier for the lightweight BGAppRefresh task: drains the outbox and
    /// refreshes entitlement. Must appear in `BGTaskSchedulerPermittedIdentifiers`.
    /// concurrency-invariant: an immutable compile-time constant `let` string;
    /// never written, so concurrent reads cannot race.
    nonisolated(unsafe) public static let appRefreshIdentifier = "com.chapterflow.ios.syncRefresh"

    /// Identifier for the heavier BGProcessing task: resumes interrupted downloads
    /// and prefetches the next chapter of in-progress books.
    /// Must appear in `BGTaskSchedulerPermittedIdentifiers`.
    /// concurrency-invariant: immutable constant `let` string; read-only, no race.
    nonisolated(unsafe) public static let processingIdentifier = "com.chapterflow.ios.contentPrefetch"

    // MARK: - Dependencies (closure-injected)

    /// The refresh work (drain outbox + refresh entitlement) and the processing
    /// work (resume interrupted downloads, prefetch next chapters), with the gate.
    private let lanes: BackgroundWorkLanes

    // MARK: - Logger

    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "BackgroundSync")

    // MARK: - Init

    public init(
        onAppRefreshWork: @escaping @Sendable () async -> Void,
        onProcessingWork: @escaping @Sendable () async -> Void
    ) {
        lanes = BackgroundWorkLanes(
            conditions: {
                BackgroundWorkConditions(
                    isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    isBackgroundRefreshDenied: UIApplication.shared.backgroundRefreshStatus == .denied
                )
            },
            onRefreshWork: onAppRefreshWork,
            onProcessingWork: onProcessingWork
        )
    }

    // MARK: - Registration

    // BGTaskScheduler throws if the same identifier is registered twice.
    // AppModel.init is called on every SwiftUI body evaluation so guard with
    // a static flag (the coordinator instance changes but the scheduler does not).
    // concurrency-invariant: written only from `registerBackgroundTasks()`, which
    // is invoked once during app launch on the main thread; it is a launch-time
    // idempotency latch, never mutated concurrently.
    nonisolated(unsafe) private static var bgTasksRegistered = false

    /// Registers both BG task handlers with `BGTaskScheduler`.
    ///
    /// Must be called before the app finishes launching (i.e. from `AppModel.init`).
    /// No-op after the first call (BGTaskScheduler throws on duplicate registration).
    public nonisolated func registerBackgroundTasks() {
        guard !Self.bgTasksRegistered else { return }
        Self.bgTasksRegistered = true
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.appRefreshIdentifier,
            using: nil
        ) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let box = AppRefreshTaskBox(refreshTask)
            Task { @MainActor [weak self, box] in
                await self?.handleAppRefresh(box.task)
            }
        }

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.processingIdentifier,
            using: nil
        ) { [weak self] task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let box = ProcessingTaskBox(processingTask)
            Task { @MainActor [weak self, box] in
                await self?.handleProcessing(box.task)
            }
        }
    }

    // MARK: - Scheduling

    /// Schedules both BG tasks. Call when the scene enters `.background`.
    public nonisolated func scheduleBackgroundTasks() {
        scheduleAppRefresh()
        scheduleProcessing()
    }

    private nonisolated func scheduleAppRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.appRefreshIdentifier)
        // Run no earlier than 15 minutes from now.
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Non-fatal: the system refuses the request when background refresh is
            // disabled by the user or the app hasn't been used recently enough.
        }
    }

    private nonisolated func scheduleProcessing() {
        let request = BGProcessingTaskRequest(identifier: Self.processingIdentifier)
        request.requiresNetworkConnectivity = true
        // Allow running on battery; system will opportunistically prefer charging.
        request.requiresExternalPower = false
        // Run no earlier than 30 minutes from now.
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Non-fatal.
        }
    }

    // MARK: - Foreground trigger

    /// Triggers a lightweight app-refresh cycle immediately.
    ///
    /// Call when `scenePhase` transitions to `.active`. Coalesces with any in-flight
    /// BG-refresh work: if a BGAppRefresh cycle is already running it is cancelled
    /// and a fresh pass starts. Never gated: see ``BackgroundWorkLanes``.
    public func triggerForegroundSync() {
        logger.info("BackgroundSync: foreground sync started")
        lanes.startForegroundRefresh()
    }

    /// Cancels and joins every retained background-work task.
    ///
    /// This is the account-lifetime teardown boundary, and repeated calls are
    /// harmless.
    public func cancelActiveWork() async {
        await lanes.cancelActiveWork()
    }

    // MARK: - BGAppRefresh handler

    private func handleAppRefresh(_ task: BGAppRefreshTask) async {
        // Re-schedule immediately so the chain stays alive regardless of outcome.
        scheduleAppRefresh()

        guard lanes.permitsProactiveWork else {
            logger.info("BackgroundSync: skipping BGAppRefresh (not permitted)")
            task.setTaskCompleted(success: true)
            return
        }

        let box = AppRefreshTaskBox(task)
        logger.info("BackgroundSync: BGAppRefresh started")
        let handle = lanes.startRefresh { box.task.setTaskCompleted(success: true) }
        task.expirationHandler = {
            handle.cancel()
            task.setTaskCompleted(success: false)
        }
        await handle.value
    }

    // MARK: - BGProcessing handler

    private func handleProcessing(_ task: BGProcessingTask) async {
        // Re-schedule immediately.
        scheduleProcessing()

        let box = ProcessingTaskBox(task)
        guard let handle = lanes.startProcessing(completion: { box.task.setTaskCompleted(success: true) }) else {
            logger.info("BackgroundSync: skipping BGProcessing (not permitted)")
            task.setTaskCompleted(success: true)
            return
        }
        logger.info("BackgroundSync: BGProcessing started")
        task.expirationHandler = {
            handle.cancel()
            task.setTaskCompleted(success: false)
        }
        await handle.value
    }

    #if DEBUG
    /// Starts both work classes without BGTaskScheduler so cancellation is deterministic in tests.
    func startActiveWorkForTesting() {
        lanes.startRefresh {}
        lanes.startProcessing()
    }

    var activeWorkCountForTesting: Int { lanes.activeWorkCount }
    #endif
}
#endif
