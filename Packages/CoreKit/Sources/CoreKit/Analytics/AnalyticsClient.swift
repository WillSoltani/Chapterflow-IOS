import Foundation

/// Fire-and-forget analytics sink.
///
/// `track`/`beacon` are intentionally non-`async` and non-throwing: analytics is
/// best-effort and must never surface an error to the UI or block a user action.
/// Delivery happens on a background task; an event leaves the queue only after
/// the server answered 2xx, or after a 4xx the server will never accept.
public protocol AnalyticsClient: Sendable {
    /// Records a typed funnel event. Queued, then delivered one request per event.
    func track(_ event: AnalyticsEvent)
    /// Records a registered named signal and flushes at once, e.g. for
    /// moments where the app may be about to background/terminate.
    func beacon(_ name: String, properties: [String: String])
    /// Forces any buffered events to be delivered now.
    func flush() async
}

public extension AnalyticsClient {
    func beacon(_ name: String) { beacon(name, properties: [:]) }
}

/// The transport that actually delivers analytics payloads. Abstracted so the
/// default client stays free of any `Networking` dependency and is trivially
/// testable with a spy.
public protocol AnalyticsTransport: Sendable {
    /// POSTs `payload` to `path` (relative to the API base). Returns only when
    /// the server answered 2xx and accepted the event; every other outcome
    /// throws (``AnalyticsTransportError`` for an HTTP status or a decline),
    /// and the client never counts a throw as delivery (CL-067).
    func send(path: String, payload: Data) async throws
}

/// Why a transport did not deliver an analytics request.
public enum AnalyticsTransportError: Error, Equatable, Sendable {
    /// The server answered with this non-2xx status.
    case httpStatus(Int)
    /// The response was not an HTTP response.
    case notHTTP
    /// The server answered 2xx with `"accepted": false` (`beacon/route.ts:88-96`:
    /// the account is not opted in server-side, or no analytics table exists).
    /// The event is resolved, never re-sent, and consent is not changed.
    case declined
}

/// What the client counted while delivering, for tests and the debug menu.
/// None of these is ever counted as delivered except ``delivered``.
public struct AnalyticsDeliveryStats: Sendable, Equatable {
    /// Requests the server answered 2xx and accepted.
    public internal(set) var delivered = 0
    /// Beacons answered 2xx with `"accepted": false`: resolved, never re-sent.
    public internal(set) var declined = 0
    /// Events dropped after a non-retryable 4xx (not 401, 408 or 429).
    public internal(set) var rejected = 0
    /// Records with no deployed-valid request: discarded, never sent.
    public internal(set) var unmappable = 0

    public init() {}
}

/// Privacy-safe failures raised while opening required account-owned analytics storage.
///
/// Cases intentionally carry no paths or namespace values so callers can report the
/// category without exposing an account-derived identifier.
public enum AnalyticsDurableStorageFailure: Error, Equatable, Sendable {
    /// The supplied namespace was not an opaque namespace produced by `AccountContext`.
    case invalidStorageNamespace
    /// The account-owned queue directory could not be located or created.
    case requiredAccountDirectory
}

// MARK: - Default client

/// The production `AnalyticsClient`: queues events and delivers each one as
/// the single request ``AnalyticsWireMapping`` maps it to, never throwing to
/// callers. Enforces the account's analytics consent at a
/// single choke point — optional events are collected only while consent is
/// `.granted` (default `.denied`) and are dropped, never queued, otherwise.
///
/// When initialised with a `diskQueue`, events are persisted to disk immediately
/// on every `track()` call and survive process kills / crashes. On next launch,
/// call `flush()` early in the app lifecycle to drain any residual events from
/// the previous session.
///
/// When `diskQueue` is `nil` (the default), the client uses an in-memory buffer —
/// suitable for tests and SwiftUI Previews.
public actor DefaultAnalyticsClient: AnalyticsClient {
    /// Relative API path of the one analytics route the native signals use.
    /// No native signal is one of the seven reader-funnel events
    /// `POST /book/me/analytics/track` accepts, so nothing is sent there
    /// (``AnalyticsWireMapping``).
    enum Path {
        static let beacon = "/book/me/analytics/beacon"
    }

    private let transport: AnalyticsTransport
    private let batchSize: Int
    private let now: @Sendable () -> Date
    private let log = AppLog(category: .analytics)
    // Disk-backed queue for durability. nil = in-memory only (tests/previews).
    private let diskQueue: DiskQueue?
    nonisolated private let workPermit: SessionWorkPermit

    // In-memory fallback used when diskQueue is nil.
    private var memoryBuffer: [QueuedAnalyticsEvent] = []
    /// The consent choke point (CF-029): optional events are collected only
    /// while this is `.granted`. Default `.denied` so nothing is collected
    /// before the account explicitly opts in.
    private var consent: AnalyticsConsent
    private var sessionSuspended = false
    private var pendingWork: [UUID: Task<Void, Never>] = [:]
    private var isFlushInProgress = false
    private var flushRequested = false
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    /// What delivery counted (never `delivered` for a non-2xx).
    public private(set) var deliveryStats = AnalyticsDeliveryStats()

    /// Public initializer with in-memory buffering only. Use
    /// ``makeDurable(transport:batchSize:consent:storageNamespace:workPermit:)``
    /// for the disk-backed production path.
    ///
    /// Consent defaults to `.denied`: a freshly constructed facade collects
    /// nothing until `setConsent(.granted)` is called.
    public init(
        transport: AnalyticsTransport,
        consent: AnalyticsConsent = .denied,
        batchSize: Int = 20,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.batchSize = max(1, batchSize)
        self.consent = consent
        self.workPermit = workPermit
        self.now = now
        self.diskQueue = nil
    }

    /// Internal initializer for tests: allows injecting a `DiskQueue` directly
    /// (`DiskQueue` is internal so it cannot appear in a `public` signature).
    init(
        transport: AnalyticsTransport,
        consent: AnalyticsConsent = .denied,
        batchSize: Int = 20,
        now: @escaping @Sendable () -> Date = { Date() },
        diskQueue: DiskQueue?,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) {
        self.transport = transport
        self.batchSize = max(1, batchSize)
        self.consent = consent
        self.now = now
        self.diskQueue = diskQueue
        self.workPermit = workPermit
    }

    // MARK: - Factory

    /// Creates a production client backed by a disk queue in Application Support.
    ///
    /// The queue file survives process kills and crashes. Call `flush()` early in
    /// the app lifecycle to drain any events from the previous session.
    public static func makeDurable(
        transport: AnalyticsTransport,
        consent: AnalyticsConsent = .denied,
        batchSize: Int = 20,
        storageNamespace: String,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) throws -> DefaultAnalyticsClient {
        let applicationSupport: URL
        do {
            applicationSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
        } catch {
            throw AnalyticsDurableStorageFailure.requiredAccountDirectory
        }

        return try makeDurable(
            transport: transport,
            consent: consent,
            batchSize: batchSize,
            storageNamespace: storageNamespace,
            applicationSupportDirectory: applicationSupport,
            workPermit: workPermit
        )
    }

    /// Deterministic filesystem seam used by package tests.
    static func makeDurable(
        transport: AnalyticsTransport,
        consent: AnalyticsConsent = .denied,
        batchSize: Int = 20,
        storageNamespace: String,
        applicationSupportDirectory: URL,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) throws -> DefaultAnalyticsClient {
        guard isValidAccountStorageNamespace(storageNamespace) else {
            throw AnalyticsDurableStorageFailure.invalidStorageNamespace
        }

        let directory = applicationSupportDirectory
            .appendingPathComponent("com.chapterflow", isDirectory: true)
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(storageNamespace, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            throw AnalyticsDurableStorageFailure.requiredAccountDirectory
        }

        let queue = DiskQueue(
            fileURL: directory.appendingPathComponent("analytics_queue.json")
        )
        return DefaultAnalyticsClient(
            transport: transport,
            consent: consent,
            batchSize: batchSize,
            diskQueue: queue,
            workPermit: workPermit
        )
    }

    private static func isValidAccountStorageNamespace(_ value: String) -> Bool {
        let prefix = "account-v1-"
        guard value.hasPrefix(prefix) else { return false }
        let digest = value.dropFirst(prefix.count)
        guard digest.count == 64 else { return false }
        return digest.allSatisfy { character in
            character.isNumber || ("a"..."f").contains(character)
        }
    }

    // MARK: - AnalyticsClient (non-throwing, fire-and-forget)

    public nonisolated func track(_ event: AnalyticsEvent) {
        guard let ticket = try? workPermit.begin() else { return }
        Task { await self.scheduleRecord(event, ticket: ticket) }
    }

    public nonisolated func beacon(_ name: String, properties: [String: String]) {
        guard let ticket = try? workPermit.begin() else { return }
        Task { await self.scheduleBeacon(name: name, properties: properties, ticket: ticket) }
    }

    // MARK: - Consent

    /// The single consent choke point (CF-029). Optional events are collected
    /// only while consent is `.granted`. Revoking consent discards buffered
    /// events (memory and disk) so nothing already queued is sent; subsequent
    /// optional events are dropped, never buffered.
    public func setConsent(_ value: AnalyticsConsent) async {
        consent = value
        guard value == .denied else { return }
        memoryBuffer.removeAll()
        if let ticket = try? workPermit.begin() {
            _ = try? await diskQueue?.clear(permit: workPermit, ticket: ticket)
        }
    }

    /// Back-compatible opt-out shim expressed in terms of consent: opting out
    /// denies consent, opting back in grants it.
    public func setOptedOut(_ value: Bool) async {
        await setConsent(value ? .denied : .granted)
    }

    /// Stops this account-owned client without deleting its durable queue.
    ///
    /// Ordinary sign-out is a lifetime boundary, not an analytics-consent
    /// change. Pending events remain in the opaque account namespace so a
    /// later session for the same account can resume delivery under D-05.
    public func suspendForSessionBoundary() async {
        sessionSuspended = true
        let tasks = Array(pendingWork.values)
        tasks.forEach { $0.cancel() }
        for task in tasks {
            await task.value
        }
        pendingWork.removeAll()
    }

    /// Re-enables the same account-owned client after a reversible sign-out
    /// attempt fails. Consent state remains independent from session suspension.
    public func resumeAfterSessionBoundary() {
        sessionSuspended = false
    }

    // MARK: - Internal async core (also the seam used by tests)

    /// Records an event, persisting to disk immediately (when a disk queue is
    /// configured) and auto-flushing once the batch size is reached.
    func record(_ event: AnalyticsEvent) async {
        guard let ticket = try? workPermit.begin() else { return }
        await record(event, ticket: ticket)
    }

    private func record(_ event: AnalyticsEvent, ticket: UInt64) async {
        await record(name: event.name, properties: event.properties, ticket: ticket)
    }

    private func record(name: String, properties: [String: String], ticket: UInt64) async {
        guard !Task.isCancelled, consent == .granted, !sessionSuspended else { return }
        guard (try? workPermit.validate(ticket)) != nil else { return }
        // A name with no deployed-valid request is counted here, never stored.
        guard AnalyticsWireMapping.canMap(name: name, properties: properties) else {
            deliveryStats.unmappable += 1
            log.error("analytics signal has no deployed request; discarded (\(self.deliveryStats.unmappable) so far)")
            return
        }
        let queuedEvent = QueuedAnalyticsEvent(
            signal: AnalyticsSignalRecord(name: name, properties: properties, timestamp: now())
        )

        if let diskQueue {
            do {
                let count = try await diskQueue.enqueue(
                    [queuedEvent],
                    permit: workPermit,
                    ticket: ticket
                )
                if count >= batchSize { await flush() }
            } catch is CancellationError {
                return
            } catch {
                log.error("disk enqueue failed")
            }
        } else {
            do {
                try workPermit.commit(ticket) {
                    memoryBuffer.append(queuedEvent)
                }
                if memoryBuffer.count >= batchSize { await flush() }
            } catch is CancellationError {
                return
            } catch {
                log.error("memory enqueue failed")
            }
        }
    }

    public func flush() async {
        guard let ticket = try? workPermit.begin() else { return }
        guard !Task.isCancelled, consent == .granted, !sessionSuspended else { return }
        guard (try? workPermit.validate(ticket)) != nil else { return }
        if isFlushInProgress {
            flushRequested = true
            await withCheckedContinuation { continuation in
                flushWaiters.append(continuation)
            }
            return
        }

        isFlushInProgress = true
        flushRequested = false

        let snapshot: [QueuedAnalyticsEvent]
        if let diskQueue {
            snapshot = (try? await diskQueue.snapshot(permit: workPermit, ticket: ticket)) ?? []
        } else {
            snapshot = memoryBuffer
        }
        await deliver(snapshot, ticket: ticket)

        await finishFlushCycle(ticket: ticket)
    }

    /// Completes one single-flight snapshot and services an overlapping caller
    /// without allowing two transport/removal cycles to overlap.
    private func finishFlushCycle(ticket: UInt64) async {
        let shouldRepeat = flushRequested &&
            !Task.isCancelled &&
            consent == .granted &&
            !sessionSuspended &&
            (try? workPermit.validate(ticket)) != nil
        isFlushInProgress = false

        if shouldRepeat {
            await flush()
            return
        }

        flushRequested = false
        let waiters = flushWaiters
        flushWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }

    /// Delivers `snapshot` in order, one request per event (CL-067).
    ///
    /// An event is removed from the queue only when it is resolved: a 2xx
    /// (delivered, or declined by a beacon's `"accepted": false`), a
    /// non-retryable 4xx (dropped and counted, never delivered) or no
    /// deployed-valid request (discarded and counted). Offline, a missing
    /// token, 401, 408, 429 and 5xx keep it and every later event queued, in
    /// order, for the next flush. Consent is re-checked before every request,
    /// so an opt-out in the middle of a flush stops it before the next send.
    private func deliver(_ snapshot: [QueuedAnalyticsEvent], ticket: UInt64) async {
        for queued in snapshot {
            guard !Task.isCancelled, consent == .granted, !sessionSuspended,
                  (try? workPermit.validate(ticket)) != nil else { return }
            switch AnalyticsWireMapping.body(for: queued.signal) {
            case .failure:
                deliveryStats.unmappable += 1
                log.error("queued analytics record has no deployed request; discarded")
            case .success(let body):
                switch await sendMapped(body) {
                case .delivered:
                    deliveryStats.delivered += 1
                case .declined:
                    deliveryStats.declined += 1
                case .rejected:
                    deliveryStats.rejected += 1
                    log.error("analytics event rejected by the server; dropped (\(self.deliveryStats.rejected) so far)")
                case .retained:
                    log.error("analytics delivery retained the queue")
                    return
                case .cancelled:
                    return
                }
            }
            guard resolve(queued, ticket: ticket) else { return }
            await removeFromDisk(queued, ticket: ticket)
        }
    }

    /// What one request did with its event.
    enum SendOutcome {
        case delivered, declined, rejected, retained, cancelled
    }

    /// The one analytics send: a mapped body to the beacon route. No native
    /// signal is one of the seven reader-funnel events of
    /// `POST /book/me/analytics/track` (``AnalyticsWireMapping``).
    func sendMapped(_ body: Data) async -> SendOutcome {
        do {
            try await transport.send(path: Path.beacon, payload: body)
            return Task.isCancelled ? .cancelled : .delivered
        } catch is CancellationError {
            return .cancelled
        } catch AnalyticsTransportError.declined {
            return .declined
        } catch {
            return Self.isPermanentRejection(error) ? .rejected : .retained
        }
    }

    /// A 4xx the server will answer the same way on every retry. 401 (token),
    /// 408 (timeout) and 429 (rate limit) are transient and keep the event.
    static func isPermanentRejection(_ error: any Error) -> Bool {
        guard case .httpStatus(let status) = error as? AnalyticsTransportError else { return false }
        return (400..<500).contains(status) && ![401, 408, 429].contains(status)
    }

    /// Removes one resolved event from the in-memory buffer; `false` when the
    /// session boundary invalidated this flush.
    private func resolve(_ queued: QueuedAnalyticsEvent, ticket: UInt64) -> Bool {
        guard diskQueue == nil else { return true }
        do {
            try workPermit.commit(ticket) {
                memoryBuffer.removeAll { $0.id == queued.id }
            }
            return true
        } catch {
            return false
        }
    }

    private func removeFromDisk(_ queued: QueuedAnalyticsEvent, ticket: UInt64) async {
        guard let diskQueue else { return }
        do {
            try await diskQueue.removeDelivered([queued], permit: workPermit, ticket: ticket)
        } catch {
            log.error("analytics queue removal failed")
        }
    }

    /// Records a registered named signal and flushes the queue at once.
    func deliverBeacon(name: String, properties: [String: String]) async {
        guard let ticket = try? workPermit.begin() else { return }
        await record(name: name, properties: properties, ticket: ticket)
        await flush()
    }

    /// Current number of in-memory buffered events (test seam + debug menu).
    public var bufferedCount: Int { memoryBuffer.count }

    /// Deterministic single-flight test seam.
    var hasPendingFlushForTest: Bool { !flushWaiters.isEmpty }

    /// Number of events currently persisted on disk (available when disk-backed).
    public func diskQueueCount() async -> Int {
        await diskQueue?.count ?? 0
    }

    private func scheduleRecord(_ event: AnalyticsEvent, ticket: UInt64) {
        guard consent == .granted, !sessionSuspended else { return }
        guard (try? workPermit.validate(ticket)) != nil else { return }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.record(event, ticket: ticket)
            await self.finishPendingWork(id)
        }
        pendingWork[id] = task
    }

    private func scheduleBeacon(
        name: String,
        properties: [String: String],
        ticket: UInt64
    ) {
        guard consent == .granted, !sessionSuspended else { return }
        guard (try? workPermit.validate(ticket)) != nil else { return }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.deliverBeacon(name: name, properties: properties)
            await self.finishPendingWork(id)
        }
        pendingWork[id] = task
    }

    private func finishPendingWork(_ id: UUID) {
        pendingWork[id] = nil
    }
}

// MARK: - URLSession transport

/// The default `AnalyticsTransport`, posting JSON to the API with a Bearer token.
///
/// Kept deliberately minimal (no envelope decoding, no retries): it returns
/// only on a 2xx and throws ``AnalyticsTransportError/httpStatus(_:)`` on every
/// other status, so the client never mistakes a rejection for delivery
/// (CL-067). Lives in `CoreKit` to avoid a dependency on `Networking` (which
/// itself depends on `CoreKit`).
public struct URLSessionAnalyticsTransport: AnalyticsTransport {
    private let baseURL: URL
    private let session: URLSession
    private let tokenProvider: @Sendable () async -> String?

    /// - Parameters:
    ///   - baseURL: The API base URL (e.g. from `AppConfig.apiBaseURL`).
    ///   - session: The `URLSession` to use (injectable for tests).
    ///   - tokenProvider: Supplies the current Cognito `id_token`, if any.
    public init(
        baseURL: URL,
        session: URLSession = .shared,
        tokenProvider: @escaping @Sendable () async -> String?
    ) {
        self.baseURL = baseURL
        self.session = session
        self.tokenProvider = tokenProvider
    }

    public func send(path: String, payload: Data) async throws {
        let url = baseURL.appending(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let token = await tokenProvider() else {
            throw AppError.unauthenticated
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = payload
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AnalyticsTransportError.notHTTP }
        guard (200..<300).contains(http.statusCode) else {
            throw AnalyticsTransportError.httpStatus(http.statusCode)
        }
        if AnalyticsWireMapping.isDeclined(responseBody: data) {
            throw AnalyticsTransportError.declined
        }
    }
}

/// A no-op analytics client for previews, tests, and disabled states.
public struct NoopAnalyticsClient: AnalyticsClient {
    public init() {}
    public func track(_ event: AnalyticsEvent) {}
    public func beacon(_ name: String, properties: [String: String]) {}
    public func flush() async {}
}
