import Foundation
import os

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

// MARK: - Launch registration (NL-app-store-submission-17)

/// One `BGTaskScheduler` identifier the app registers at launch, with the
/// request it is (re)scheduled as. Every identifier in
/// `BGTaskSchedulerPermittedIdentifiers` is one of ``all``.
public struct BackgroundTaskIdentity: Sendable, Hashable {
    /// Which `BGTaskRequest` the identifier is scheduled as.
    public enum Kind: Sendable, Hashable {
        /// `BGAppRefreshTaskRequest`.
        case appRefresh
        /// `BGProcessingTaskRequest` that needs the network and runs on battery.
        case processing
    }

    public let identifier: String
    public let kind: Kind
    /// How far from now a (re)scheduled request may begin.
    public let earliestBeginDelay: TimeInterval

    /// Drains the outbox and refreshes entitlement.
    public static let syncRefresh = BackgroundTaskIdentity(
        identifier: "com.chapterflow.ios.syncRefresh", kind: .appRefresh, earliestBeginDelay: 15 * 60
    )
    /// Resumes interrupted downloads and prefetches next chapters.
    public static let contentPrefetch = BackgroundTaskIdentity(
        identifier: "com.chapterflow.ios.contentPrefetch", kind: .processing, earliestBeginDelay: 30 * 60
    )
    /// Refreshes the session's tokens ahead of Cognito's one-hour expiry.
    public static let tokenRefresh = BackgroundTaskIdentity(
        identifier: "com.chapterflow.ios.tokenRefresh", kind: .appRefresh, earliestBeginDelay: 60 * 60
    )

    /// Every identifier the launch registrar registers, each exactly once.
    public static let all: [BackgroundTaskIdentity] = [.syncRefresh, .contentPrefetch, .tokenRefresh]
}

/// A task the system delivered: a `BGTask` on iOS, a recording fake in tests.
public protocol DeliveredBackgroundTask: AnyObject, Sendable {
    func setTaskCompleted(success: Bool)
    func setExpirationHandler(_ handler: (@Sendable () -> Void)?)
}

/// The system scheduler, narrowed to the two calls launch registration makes.
public protocol BackgroundTaskScheduling: Sendable {
    /// Registers `launchHandler` for `identifier`. `false` when the system refused it.
    func register(
        identifier: String,
        launchHandler: @escaping @Sendable (any DeliveredBackgroundTask) -> Void
    ) -> Bool
    /// Submits a request for `task` that begins no earlier than `earliestBegin`.
    func submit(_ task: BackgroundTaskIdentity, earliestBegin: Date)
}

/// One delivered task, completed exactly once.
///
/// The system task wants exactly one `setTaskCompleted`. Work that finishes,
/// an expiration that cancels it, and the registrar's own safety net can all
/// try to complete it; only the first reaches the system.
public final class BackgroundTaskRun: Sendable {
    public let identity: BackgroundTaskIdentity
    private let task: any DeliveredBackgroundTask
    private let state = OSAllocatedUnfairLock(initialState: RunState())

    private struct RunState: Sendable {
        var isCompleted = false
        var isExpired = false
        var cancelWork: (@Sendable () -> Void)?
    }

    init(identity: BackgroundTaskIdentity, task: any DeliveredBackgroundTask) {
        self.identity = identity
        self.task = task
    }

    /// Completes the task. Only the first call reaches the system.
    ///
    /// - Returns: whether this call was the one that completed it.
    @discardableResult
    public func complete(success: Bool) -> Bool {
        let isFirst = state.withLock { run -> Bool in
            guard !run.isCompleted else { return false }
            run.isCompleted = true
            return true
        }
        if isFirst { task.setTaskCompleted(success: success) }
        return isFirst
    }

    /// What expiration cancels. Runs at once when the task already expired.
    public func onExpiration(_ cancelWork: @escaping @Sendable () -> Void) {
        let alreadyExpired = state.withLock { run -> Bool in
            guard !run.isExpired else { return true }
            run.cancelWork = cancelWork
            return false
        }
        if alreadyExpired { cancelWork() }
    }

    /// The system's expiration: cancels the work, then completes unsuccessfully.
    func expire() {
        let cancelWork = state.withLock { run -> (@Sendable () -> Void)? in
            run.isExpired = true
            defer { run.cancelWork = nil }
            return run.cancelWork
        }
        cancelWork?()
        complete(success: false)
    }

    public var isCompleted: Bool { state.withLock(\.isCompleted) }
}

/// Registers every background-task identifier at launch, synchronously, and
/// routes each delivery to the handler attached for it (NL-app-store-submission-17).
///
/// `BGTaskScheduler` requires registration before the app finishes launching,
/// and raises on a duplicate. So ``registerAtLaunch()`` runs once, from
/// `ChapterFlowApp.init()`, before the storage bootstrap and with no
/// suspension point; it is the only caller of `BGTaskScheduler.shared.register(`.
/// The services that do the work (``BackgroundSyncCoordinator``, AuthKit's
/// `SessionManager`) only ``attach(_:handler:)`` once the app graph exists.
///
/// A task delivered before anything is attached does no account work: it is
/// rescheduled and completed unsuccessfully. Every delivered task is completed
/// exactly once (``BackgroundTaskRun``), and its expiration cancels the work
/// and completes it.
public final class BackgroundTaskLaunchRegistrar: Sendable {
    /// Work for one delivered task. It completes `run` itself when it can say
    /// how the work went; when it returns without doing so, the registrar
    /// completes it unsuccessfully.
    public typealias Handler = @MainActor @Sendable (BackgroundTaskRun) async -> Void

    private let scheduler: any BackgroundTaskScheduling
    private let now: @Sendable () -> Date
    private let state = OSAllocatedUnfairLock(initialState: RegistrarState())

    private struct RegistrarState: Sendable {
        var didRegister = false
        var registered: Set<String> = []
        var handlers: [String: Handler] = [:]
    }

    public init(scheduler: any BackgroundTaskScheduling, now: @escaping @Sendable () -> Date = { Date() }) {
        self.scheduler = scheduler
        self.now = now
    }

    /// Registers every ``BackgroundTaskIdentity/all`` identifier with the
    /// scheduler, synchronously. A second call registers nothing.
    ///
    /// - Returns: `false` when an earlier call already registered.
    @discardableResult
    public func registerAtLaunch() -> Bool {
        let isFirst = state.withLock { registrar -> Bool in
            guard !registrar.didRegister else { return false }
            registrar.didRegister = true
            return true
        }
        guard isFirst else { return false }
        for identity in BackgroundTaskIdentity.all {
            let accepted = scheduler.register(identifier: identity.identifier) { [self] task in
                deliver(task, as: identity)
            }
            if accepted { state.withLock { _ = $0.registered.insert(identity.identifier) } }
        }
        return true
    }

    /// The identifiers the scheduler accepted.
    public var registeredIdentifiers: Set<String> { state.withLock(\.registered) }

    /// Routes deliveries of `identity` to `handler`, replacing any earlier one.
    public func attach(_ identity: BackgroundTaskIdentity, handler: @escaping Handler) {
        state.withLock { $0.handlers[identity.identifier] = handler }
    }

    /// Submits the next request for `identity`.
    public func schedule(_ identity: BackgroundTaskIdentity) {
        scheduler.submit(identity, earliestBegin: now().addingTimeInterval(identity.earliestBeginDelay))
    }

    /// One delivery. Returns the task running the handler, or `nil` when no
    /// handler is attached and the delivery was completed here.
    @discardableResult
    func deliver(_ task: any DeliveredBackgroundTask, as identity: BackgroundTaskIdentity) -> Task<Void, Never>? {
        let run = BackgroundTaskRun(identity: identity, task: task)
        task.setExpirationHandler { run.expire() }
        guard let handler = state.withLock({ $0.handlers[identity.identifier] }) else {
            // Before the app graph exists there is no account to work for:
            // keep the chain alive and say no work was done.
            schedule(identity)
            run.complete(success: false)
            return nil
        }
        return Task { @MainActor in
            await handler(run)
            // The safety net: a no-op when the handler completed the run.
            run.complete(success: false)
        }
    }
}

#if os(iOS)
import BackgroundTasks
import UIKit

// MARK: - The system scheduler

// BGTask is an ObjC class whose mutation points (setTaskCompleted,
// expirationHandler) are thread-safe by design. The box lets a delivered task
// cross into the registrar without a retroactive Sendable conformance that
// could collide with AuthKit's own extension on BGAppRefreshTask.
// concurrency-invariant: the box stores an immutable `let task`; the wrapped
// system task's own mutation points are thread-safe, so the box adds no
// unsynchronized shared state of its own.
private final class SystemDeliveredTask: DeliveredBackgroundTask, @unchecked Sendable {
    let task: BGTask
    init(_ task: BGTask) { self.task = task }

    func setTaskCompleted(success: Bool) { task.setTaskCompleted(success: success) }

    func setExpirationHandler(_ handler: (@Sendable () -> Void)?) { task.expirationHandler = handler }
}

/// `BGTaskScheduler.shared`, the one production ``BackgroundTaskScheduling``.
struct SystemBackgroundTaskScheduler: BackgroundTaskScheduling {
    func register(
        identifier: String,
        launchHandler: @escaping @Sendable (any DeliveredBackgroundTask) -> Void
    ) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            launchHandler(SystemDeliveredTask(task))
        }
    }

    func submit(_ task: BackgroundTaskIdentity, earliestBegin: Date) {
        let request: BGTaskRequest
        switch task.kind {
        case .appRefresh:
            request = BGAppRefreshTaskRequest(identifier: task.identifier)
        case .processing:
            let processing = BGProcessingTaskRequest(identifier: task.identifier)
            processing.requiresNetworkConnectivity = true
            // Allow running on battery; the system opportunistically prefers charging.
            processing.requiresExternalPower = false
            request = processing
        }
        request.earliestBeginDate = earliestBegin
        // Non-fatal: the system refuses the request when background refresh is
        // disabled by the user or the app hasn't been used recently enough.
        try? BGTaskScheduler.shared.submit(request)
    }
}

extension BackgroundTaskLaunchRegistrar {
    /// The process's registrar, over `BGTaskScheduler.shared`.
    /// `ChapterFlowApp.init()` calls ``registerAtLaunch()`` on it.
    public static let shared = BackgroundTaskLaunchRegistrar(scheduler: SystemBackgroundTaskScheduler())
}

// MARK: - BackgroundSyncCoordinator

/// Wires ``SyncEngine`` and ``DownloadManager`` into `BGTaskScheduler`.
///
/// Lives in `CoreKit` so it is independent of feature packages. All actual work
/// is injected as `@Sendable` closures, keeping this class free of LibraryFeature
/// or SyncEngine imports.
///
/// **Lifecycle:**
/// 1. `ChapterFlowApp.init()` registers both identifiers through
///    ``BackgroundTaskLaunchRegistrar``, before the app finishes launching.
/// 2. Create in `AppModel.init()`; ``registerBackgroundTasks()`` attaches this
///    coordinator's handlers once the app graph exists. It registers nothing.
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
    public nonisolated static let appRefreshIdentifier = BackgroundTaskIdentity.syncRefresh.identifier

    /// Identifier for the heavier BGProcessing task: resumes interrupted downloads
    /// and prefetches the next chapter of in-progress books.
    /// Must appear in `BGTaskSchedulerPermittedIdentifiers`.
    public nonisolated static let processingIdentifier = BackgroundTaskIdentity.contentPrefetch.identifier

    // MARK: - Dependencies (closure-injected)

    /// The refresh work (drain outbox + refresh entitlement) and the processing
    /// work (resume interrupted downloads, prefetch next chapters), with the gate.
    private let lanes: BackgroundWorkLanes

    /// Where the identifiers were registered at launch, and where this
    /// coordinator attaches its handlers and schedules its requests.
    private nonisolated let registrar: BackgroundTaskLaunchRegistrar

    // MARK: - Logger

    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "BackgroundSync")

    // MARK: - Init

    public init(
        onAppRefreshWork: @escaping @Sendable () async -> Void,
        onProcessingWork: @escaping @Sendable () async -> Void,
        registrar: BackgroundTaskLaunchRegistrar = .shared
    ) {
        self.registrar = registrar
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

    // MARK: - Handlers (registration happens at launch)

    /// Attaches this coordinator's handlers to the identifiers
    /// ``BackgroundTaskLaunchRegistrar`` registered at launch.
    ///
    /// It never registers with the system scheduler (NL-app-store-submission-17):
    /// `BGTaskScheduler` raises on a duplicate registration, and registering
    /// here, after the asynchronous storage bootstrap, was too late. Repeated
    /// calls re-attach; the latest coordinator wins.
    public nonisolated func registerBackgroundTasks() {
        let registrar = registrar
        registrar.attach(.syncRefresh) { [weak self] run in
            guard let self else {
                registrar.schedule(.syncRefresh)
                run.complete(success: false)
                return
            }
            await self.handleAppRefresh(run)
        }
        registrar.attach(.contentPrefetch) { [weak self] run in
            guard let self else {
                registrar.schedule(.contentPrefetch)
                run.complete(success: false)
                return
            }
            await self.handleProcessing(run)
        }
    }

    // MARK: - Scheduling

    /// Schedules both BG tasks. Call when the scene enters `.background`.
    public nonisolated func scheduleBackgroundTasks() {
        registrar.schedule(.syncRefresh)
        registrar.schedule(.contentPrefetch)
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

    private func handleAppRefresh(_ run: BackgroundTaskRun) async {
        // Re-schedule immediately so the chain stays alive regardless of outcome.
        registrar.schedule(.syncRefresh)

        guard lanes.permitsProactiveWork else {
            logger.info("BackgroundSync: skipping BGAppRefresh (not permitted)")
            run.complete(success: true)
            return
        }

        logger.info("BackgroundSync: BGAppRefresh started")
        let handle = lanes.startRefresh { run.complete(success: true) }
        run.onExpiration { handle.cancel() }
        await handle.value
    }

    // MARK: - BGProcessing handler

    private func handleProcessing(_ run: BackgroundTaskRun) async {
        // Re-schedule immediately.
        registrar.schedule(.contentPrefetch)

        guard let handle = lanes.startProcessing(completion: { run.complete(success: true) }) else {
            logger.info("BackgroundSync: skipping BGProcessing (not permitted)")
            run.complete(success: true)
            return
        }
        logger.info("BackgroundSync: BGProcessing started")
        run.onExpiration { handle.cancel() }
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
