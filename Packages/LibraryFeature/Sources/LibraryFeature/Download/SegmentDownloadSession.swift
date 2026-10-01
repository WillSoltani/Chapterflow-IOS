import CryptoKit
import Foundation
import Persistence
import os

protocol SegmentDownloading: Sendable {
    var sessionIdentifier: String { get }
    func download(from url: URL, to destination: URL) async throws
    /// A transfer tagged with the name its bytes are stored under, constrained
    /// to Wi-Fi when `wifiOnly` (``DownloadNetworkPolicy/segmentRequest(for:wifiOnly:)``).
    func download(from url: URL, to destination: URL, tag: SegmentTaskTag, wifiOnly: Bool) async throws
    /// Takes the system's completion handler for this session's background
    /// events and calls it once those events have been delivered (CL-023).
    func attachBackgroundEvents(_ completion: BackgroundEventsCompletion)
    func cancelAll() async
    func invalidate() async
}

extension SegmentDownloading {
    /// A double with no background session has no events left to deliver.
    func download(from url: URL, to destination: URL, tag: SegmentTaskTag, wifiOnly: Bool) async throws {
        try await download(from: url, to: destination)
    }

    func attachBackgroundEvents(_ completion: BackgroundEventsCompletion) {
        completion.release()
    }
}

/// What a segment transfer is, carried on the task itself
/// (`URLSessionTask.taskDescription`) so it survives the process.
///
/// A background transfer can finish after the app was suspended or killed, when
/// the in-memory record of who asked for it is gone. Without this the finished
/// file was deleted by the system on return from the delegate call — bytes the
/// user paid for, dropped (CL-023). `account` is the session identifier the
/// task was made in: bytes are only ever stored by that account's session.
struct SegmentTaskTag: Codable, Sendable, Equatable {
    let account: String
    let fileKey: String
    let storageId: String
    let bookId: String
    let chapterNumber: Int

    var encoded: String? {
        (try? JSONEncoder().encode(self)).flatMap { String(bytes: $0, encoding: .utf8) }
    }

    init(account: String, fileKey: String, storageId: String, bookId: String, chapterNumber: Int) {
        self.account = account
        self.fileKey = fileKey
        self.storageId = storageId
        self.bookId = bookId
        self.chapterNumber = chapterNumber
    }

    init?(taskDescription: String?) {
        guard let data = taskDescription?.data(using: .utf8),
              let tag = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = tag
    }
}

/// A `URLSessionDownloadDelegate`-based session bridge that converts completion
/// callbacks into Swift async continuations. Audio segment files are moved to
/// their final location inside the delegate method so the temporary file cannot
/// disappear before it is persisted.
///
/// Mutable continuation state is protected by `OSAllocatedUnfairLock`; continuations
/// are removed under that lock before resumption, so every operation completes once.
final class SegmentDownloadSession: NSObject, URLSessionDownloadDelegate, SegmentDownloading {
    typealias SegmentContinuation = CheckedContinuation<Void, any Error>
    typealias InvalidationContinuation = CheckedContinuation<Void, Never>

    private enum InvalidationDisposition {
        case beginInvalidation
        case awaitExistingInvalidation
        case alreadyInvalidated
    }

    private struct PendingTask {
        let operationID: UUID
        let task: URLSessionDownloadTask
        let continuation: SegmentContinuation
        let destURL: URL
    }

    private struct State {
        var pending: [Int: PendingTask] = [:]
        var taskIdentifierByOperation: [UUID: Int] = [:]
        var cancelledBeforeRegistration: Set<UUID> = []
        var session: URLSession?
        var isInvalidated = false
        var didRequestSessionInvalidation = false
        var didBecomeInvalidCount = 0
        var invalidationWaiters: [InvalidationContinuation] = []
        var backgroundEvents: [BackgroundEventsCompletion] = []
    }

    let sessionIdentifier: String
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let configurationFactory: @Sendable (String) -> URLSessionConfiguration
    private let delegateQueue: OperationQueue?
    /// THIS account's download store, where a transfer that finished with no
    /// one waiting for it is kept (``landUnmatched(_:at:)``).
    private let landingStore: FileStore?

    init(accountNamespace: String, landingStore: FileStore? = nil) {
        sessionIdentifier = Self.sessionIdentifier(accountNamespace: accountNamespace)
        configurationFactory = Self.backgroundConfiguration(identifier:)
        delegateQueue = nil
        self.landingStore = landingStore
        super.init()
    }

    init(
        accountNamespace: String,
        configurationFactory: @escaping @Sendable (String) -> URLSessionConfiguration,
        delegateQueue: OperationQueue? = nil,
        landingStore: FileStore? = nil
    ) {
        sessionIdentifier = Self.sessionIdentifier(accountNamespace: accountNamespace)
        self.configurationFactory = configurationFactory
        self.delegateQueue = delegateQueue
        self.landingStore = landingStore
        super.init()
    }

    /// Every account's identifier starts with this; the app delegate hands any
    /// other identifier's handler straight back.
    static let identifierPrefix = "com.chapterflow.ios.audio-segment-dl.v1."

    static func sessionIdentifier(accountNamespace: String) -> String {
        let digest = SHA256.hash(data: Data(accountNamespace.utf8))
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
        return identifierPrefix + digest
    }

    private static func backgroundConfiguration(identifier: String) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.networkServiceType = .responsiveAV
        configuration.waitsForConnectivity = true
        configuration.isDiscretionary = false
        return configuration
    }

    private func sessionForWork() throws -> URLSession {
        try state.withLock { state in
            guard !state.isInvalidated else { throw CancellationError() }
            if let session = state.session { return session }
            let configuration = configurationFactory(sessionIdentifier)
            let session = URLSession(
                configuration: configuration,
                delegate: self,
                delegateQueue: delegateQueue
            )
            state.session = session
            return session
        }
    }

    func download(from url: URL, to destURL: URL) async throws {
        try await start(DownloadNetworkPolicy.segmentRequest(for: url, wifiOnly: false), to: destURL, tag: nil)
    }

    func download(from url: URL, to destURL: URL, tag: SegmentTaskTag, wifiOnly: Bool) async throws {
        try await start(DownloadNetworkPolicy.segmentRequest(for: url, wifiOnly: wifiOnly), to: destURL, tag: tag)
    }

    private func start(_ request: URLRequest, to destURL: URL, tag: SegmentTaskTag?) async throws {
        let operationID = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: SegmentContinuation) in
                let session: URLSession
                do {
                    session = try sessionForWork()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let task = session.downloadTask(with: request)
                task.taskDescription = tag?.encoded
                let shouldReject = state.withLock { state in
                    let wasCancelled = state.cancelledBeforeRegistration.remove(operationID) != nil
                    let shouldReject = state.isInvalidated || wasCancelled
                    if !shouldReject {
                        state.pending[task.taskIdentifier] = PendingTask(
                            operationID: operationID,
                            task: task,
                            continuation: continuation,
                            destURL: destURL
                        )
                        state.taskIdentifierByOperation[operationID] = task.taskIdentifier
                    }
                    return shouldReject
                }

                if shouldReject {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                } else {
                    task.resume()
                }
            }
        } onCancel: { [weak self] in
            self?.cancel(operationID: operationID)
        }
    }

    func cancelAll() async {
        let entries = drainPending(markInvalidated: false)
        cancelAndResume(entries)
        guard let session = state.withLock({ $0.session }) else { return }
        let sessionTasks = await session.allTasks
        sessionTasks.forEach { $0.cancel() }
    }

    func invalidate() async {
        let entries = drainPending(markInvalidated: true)
        cancelAndResume(entries)
        guard let session = state.withLock({ $0.session }) else { return }

        await withCheckedContinuation { continuation in
            let disposition = state.withLock { state -> InvalidationDisposition in
                if state.didBecomeInvalidCount > 0 {
                    return .alreadyInvalidated
                }
                state.invalidationWaiters.append(continuation)
                guard !state.didRequestSessionInvalidation else {
                    return .awaitExistingInvalidation
                }
                state.didRequestSessionInvalidation = true
                return .beginInvalidation
            }

            switch disposition {
            case .beginInvalidation:
                session.invalidateAndCancel()
            case .alreadyInvalidated:
                continuation.resume()
            case .awaitExistingInvalidation:
                break
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let entry = removePending(taskIdentifier: downloadTask.taskIdentifier)
        guard let entry else {
            landUnmatched(downloadTask, at: location)
            return
        }
        do {
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: entry.destURL.path) {
                try fileManager.removeItem(at: entry.destURL)
            }
            try fileManager.moveItem(at: location, to: entry.destURL)
            entry.continuation.resume()
        } catch {
            entry.continuation.resume(throwing: error)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        guard let error else { return }
        let entry = removePending(taskIdentifier: task.taskIdentifier)
        entry?.continuation.resume(throwing: error)
    }

    nonisolated func urlSession(
        _ session: URLSession,
        didBecomeInvalidWithError error: (any Error)?
    ) {
        let waiters = state.withLock { state -> [InvalidationContinuation] in
            state.isInvalidated = true
            state.didBecomeInvalidCount += 1
            if state.session === session {
                state.session = nil
            }
            let waiters = state.invalidationWaiters
            state.invalidationWaiters.removeAll()
            return waiters
        }
        waiters.forEach { $0.resume() }
        takeBackgroundEvents().forEach { $0.release() }
    }

    // MARK: - Background events (CL-023)

    func attachBackgroundEvents(_ completion: BackgroundEventsCompletion) {
        let accepted = state.withLock { state -> Bool in
            guard !state.isInvalidated else { return false }
            state.backgroundEvents.append(completion)
            return true
        }
        // Re-creating the session under this identifier is what makes the
        // system deliver the events it is holding for it.
        guard accepted, (try? sessionForWork()) != nil else {
            takeBackgroundEvents().forEach { $0.release() }
            completion.release()
            return
        }
    }

    /// The system has delivered every event queued for this session: only now
    /// may its completion handler run (it snapshots the UI and may suspend).
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        takeBackgroundEvents().forEach { $0.release() }
    }

    private func takeBackgroundEvents() -> [BackgroundEventsCompletion] {
        state.withLock { state in
            defer { state.backgroundEvents.removeAll() }
            return state.backgroundEvents
        }
    }

    /// Keeps a transfer that finished with no one waiting for it — the app was
    /// suspended or killed while it ran — under the name its tag gives, in
    /// THIS account's store, with a marker the next inventory read adopts
    /// (``LandedSegmentMarker``). A task that names another account, or none,
    /// stores nothing: its bytes are never another account's to keep.
    ///
    /// Nothing here emits a diagnostic: this file is not an audited emission
    /// site (`docs/diagnostic-emission-inventory.json`). Neither outcome is
    /// lost work — a segment that is not kept has no marker and no file, so the
    /// next inventory read does not count it and the next run fetches it again.
    private func landUnmatched(_ task: URLSessionDownloadTask, at location: URL) {
        guard let landingStore,
              let tag = SegmentTaskTag(taskDescription: task.taskDescription),
              tag.account == sessionIdentifier else {
            return
        }
        do {
            let destination = landingStore.url(for: tag.fileKey)
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: location, to: destination)
            _ = try landingStore.write(
                JSONEncoder().encode(LandedSegmentMarker(tag: tag)),
                named: LandedSegmentMarker.key(storageId: tag.storageId)
            )
        } catch {
            // Not kept: see above. The next run re-fetches what is missing.
        }
    }

    private func cancel(operationID: UUID) {
        let entry = state.withLock { state -> PendingTask? in
            guard let taskIdentifier = state.taskIdentifierByOperation.removeValue(forKey: operationID) else {
                state.cancelledBeforeRegistration.insert(operationID)
                return nil
            }
            return state.pending.removeValue(forKey: taskIdentifier)
        }
        guard let entry else { return }
        entry.task.cancel()
        entry.continuation.resume(throwing: CancellationError())
    }

    private func removePending(taskIdentifier: Int) -> PendingTask? {
        state.withLock { state in
            let entry = state.pending.removeValue(forKey: taskIdentifier)
            if let entry {
                state.taskIdentifierByOperation.removeValue(forKey: entry.operationID)
                state.cancelledBeforeRegistration.remove(entry.operationID)
            }
            return entry
        }
    }

    private func drainPending(markInvalidated: Bool) -> [PendingTask] {
        state.withLock { state in
            if markInvalidated { state.isInvalidated = true }
            let entries = Array(state.pending.values)
            state.pending.removeAll()
            state.taskIdentifierByOperation.removeAll()
            // Do not clear cancellation markers: cancellation may race registration.
            // The registering operation removes its own marker deterministically.
            return entries
        }
    }

    private func cancelAndResume(_ entries: [PendingTask]) {
        for entry in entries {
            entry.task.cancel()
            entry.continuation.resume(throwing: CancellationError())
        }
    }

    struct InvalidationSnapshot: Sendable, Equatable {
        let isInvalidated: Bool
        let hasRetainedSession: Bool
        let didBecomeInvalidCount: Int
        let waiterCount: Int
    }

    var invalidationSnapshotForTesting: InvalidationSnapshot {
        state.withLock { state in
            InvalidationSnapshot(
                isInvalidated: state.isInvalidated,
                hasRetainedSession: state.session != nil,
                didBecomeInvalidCount: state.didBecomeInvalidCount,
                waiterCount: state.invalidationWaiters.count
            )
        }
    }

    /// The requests of the transfers this session is running.
    var pendingRequestsForTesting: [URLRequest] {
        state.withLock { state in state.pending.values.compactMap(\.task.originalRequest) }
    }

    func activateSessionForTesting() throws {
        _ = try sessionForWork()
    }
}

// MARK: - The system's completion handler, called exactly once

/// One `handleEventsForBackgroundURLSession` completion handler.
///
/// The system gives the app one handler per identifier and expects it back once
/// that session's events are processed: never is a stall the OS punishes, and
/// twice is a crash. Every path that may release it — the session finishing its
/// events, the session becoming invalid, an identifier no active account owns,
/// the safety deadline — goes through ``release()``, and only the first does
/// anything.
public final class BackgroundEventsCompletion: Sendable {

    private let handler = OSAllocatedUnfairLock<(() -> Void)?>(uncheckedState: nil)

    public init(_ handler: @escaping () -> Void) {
        self.handler.withLockUnchecked { $0 = handler }
    }

    /// Calls the handler on the main thread, the first time only.
    public func release() {
        guard let handler = handler.withLockUnchecked({ state -> (() -> Void)? in
            defer { state = nil }
            return state
        }) else { return }
        if Thread.isMainThread {
            handler()
        } else {
            DispatchQueue.main.async { handler() }
        }
    }

    var isReleased: Bool { handler.withLockUnchecked { $0 == nil } }
}

// MARK: - Where the app delegate's handlers wait for their account

/// The process-wide hand-off between the app delegate and the account whose
/// background session the system is waking the app for (CL-023).
///
/// The callback can arrive before the account's scope exists (a relaunch), while
/// it is active (a suspended app woken), or for an account that is not the one
/// signed in. A handler waits here until its account's download manager claims
/// it. One whose account is not the active one is released at once when some
/// other account is active, on the next activation of another account, or at
/// the safety deadline — its events stay with the system and are never
/// delivered into another account's store.
public final class BackgroundURLSessionEvents: Sendable {

    public static let shared = BackgroundURLSessionEvents()

    private struct State {
        var pending: [String: [BackgroundEventsCompletion]] = [:]
        var claimants: [String: @Sendable (BackgroundEventsCompletion) -> Void] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let safetyDeadline: Duration

    /// - Parameter safetyDeadline: how long a handler may wait for its session
    ///   before it is released anyway (the system allows about 30 seconds).
    init(safetyDeadline: Duration = .seconds(25)) {
        self.safetyDeadline = safetyDeadline
    }

    /// The app delegate's `handleEventsForBackgroundURLSession` hand-off.
    public func deliver(identifier: String, completionHandler: @escaping () -> Void) {
        let completion = BackgroundEventsCompletion(completionHandler)
        guard identifier.hasPrefix(SegmentDownloadSession.identifierPrefix) else {
            completion.release()   // not a session this app's downloads own
            return
        }
        enum Route { case claimed(@Sendable (BackgroundEventsCompletion) -> Void), waiting, notActive }
        let route = state.withLock { state -> Route in
            if let claimant = state.claimants[identifier] { return .claimed(claimant) }
            // Another account is the active one: this identifier's scope is
            // not coming, so its handler goes back now.
            guard state.claimants.isEmpty else { return .notActive }
            state.pending[identifier, default: []].append(completion)
            return .waiting
        }
        switch route {
        case .claimed(let claimant): claimant(completion)
        case .notActive: completion.release()
        case .waiting: break
        }
        let deadline = safetyDeadline
        Task.detached {
            try? await Task.sleep(for: deadline)
            completion.release()
        }
    }

    /// An account's manager, active: takes the handlers waiting for its
    /// identifier and every later one, and releases the handlers of identifiers
    /// no active account owns.
    func register(identifier: String, claimant: @escaping @Sendable (BackgroundEventsCompletion) -> Void) {
        let (mine, orphaned) = state.withLock { state in
            state.claimants[identifier] = claimant
            let mine = state.pending.removeValue(forKey: identifier) ?? []
            let orphaned = state.pending
                .filter { state.claimants[$0.key] == nil }
                .flatMap(\.value)
            state.pending = state.pending.filter { state.claimants[$0.key] != nil }
            return (mine, orphaned)
        }
        orphaned.forEach { $0.release() }
        mine.forEach(claimant)
    }

    /// An account's manager, paused or ended: later handlers wait for it again.
    func unregister(identifier: String) {
        state.withLock { _ = $0.claimants.removeValue(forKey: identifier) }
    }

    var pendingCountForTesting: Int { state.withLock { $0.pending.values.map(\.count).reduce(0, +) } }
}
