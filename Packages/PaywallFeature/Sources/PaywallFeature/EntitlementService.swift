import Foundation
import CoreKit
import Models
import Networking
import Persistence
import Synchronization
#if canImport(UIKit)
import UIKit
#endif

enum EntitlementServiceLifecycleState: Sendable, Equatable {
    case idle
    case running
    case paused
    case stopped
}

struct EntitlementServiceLifecycleSnapshot: Sendable, Equatable {
    let state: EntitlementServiceLifecycleState
    let storeKitListenerStartCount: Int
    let foregroundListenerStartCount: Int
    let refreshTaskStartCount: Int
    let hasStoreKitListener: Bool
}

private struct EntitlementServiceTasks: Sendable {
    var storeKitListener: Task<Void, Never>?
    var foregroundListener: Task<Void, Never>?
    var refresh: Task<Void, Never>?

    mutating func takeAll() -> [Task<Void, Never>] {
        let retained = [storeKitListener, foregroundListener, refresh].compactMap { $0 }
        storeKitListener = nil
        foregroundListener = nil
        refresh = nil
        return retained
    }
}

/// What the server has said about this account's plan, as the app may display it
/// (CL-049, W2-PAYWALL invariants 6-7).
///
/// Derived from the backend entitlement only while the CF2-019 offline lease
/// honors it, so it is seeded on the first frame from an honored cached answer and
/// degrades to ``unknown`` (never ``free``) when the lease expires. ``unknown`` is
/// not "free": surfaces show "couldn't confirm your plan" with Retry for it.
public enum EntitlementPlanAuthority: Sendable, Equatable {
    /// No honored server answer: before the first answer, after failed loads with
    /// nothing cached, after the lease expired, or the session stopped. Also an
    /// honored answer whose plan this client does not recognise (V2-02).
    case unknown
    /// The server said FREE. `remainingFreeStarts` is the server's count.
    case free(remainingFreeStarts: Int)
    /// The server said PRO, which grants access. `isActive` is for display only.
    /// It is false while a failed payment is retried (`proStatus == "past_due"`),
    /// the one status the reader can act on: that Pro keeps its access and shows
    /// that the plan needs attention. A complimentary Pro may have no status.
    case pro(isActive: Bool)
}

/// The single source of truth for subscription access throughout the app.
///
/// Reconciles two inputs:
/// - **Backend entitlement** (`GET /book/me/entitlements`) — authoritative once the
///   server has processed an Apple transaction.
/// - **Local StoreKit status** from ``StoreKitService`` — may request backend
///   reconciliation, but never grants access locally.
///
/// **Cross-platform reconciliation (P4.7):** on every `refresh()`, an
/// ``EntitlementReconciler`` compares the backend state with the local StoreKit
/// subscription. When StoreKit shows an active Apple subscription the backend
/// hasn't processed yet (e.g. a renewal), it re-posts the JWS via
/// `POST /book/me/billing/apple/verify` and re-fetches the backend entitlement.
///
/// Never writes unlocks or completions client-side. Gating is always server-truth.
@Observable
@MainActor
public final class EntitlementService {

    // MARK: - Cache key

    private static let cacheKey = "com.chapterflow.entitlement.v1"

    // MARK: - Public state

    /// `true` when the server's gates open Pro for this account
    /// (`EntitlementEvaluator.isPro`: the plan decides, not `proStatus`) and the
    /// offline lease honors that answer.
    public private(set) var isPro: Bool = false

    /// What the server has said about the plan, for display (CL-049). Gating
    /// stays on ``isPro``. See ``EntitlementPlanAuthority``.
    public private(set) var planAuthority: EntitlementPlanAuthority = .unknown

    /// `true` when local StoreKit appears active but backend Pro is not active yet.
    /// This is a reconciliation signal only and never grants access.
    public private(set) var isAwaitingBackendVerification: Bool = false

    /// The raw `proSource` field from the backend entitlement.
    ///
    /// Common values: `"stripe"`, `"apple"`, `"license"`, `"gift_code"`, `"admin"`.
    /// `nil` when the user is on the free tier or the entitlement hasn't loaded yet.
    /// Use this to display source-specific messaging (e.g. "Pro via web" for Stripe).
    public private(set) var proSource: String?

    // MARK: - Private state

    private var backendEntitlement: Entitlement?
    private var storeKitStatus: SubscriptionStatus = .unknown
    private let reconciler = EntitlementReconciler()

    // MARK: - Offline entitlement lease (CF2-019)

    /// `true` when the last server-verified authority is recent enough that
    /// previously-granted access is honored offline. `false` degrades the
    /// presentation to unentitled without destroying the cached record.
    private var entitlementAuthorityHonored = true
    private var leaseState = EntitlementLeaseRecord()
    private let leaseStore: EntitlementLeaseStore
    private let leasePolicy = EntitlementLeasePolicy()
    private let now: @Sendable () -> Date

    // MARK: - Dependencies

    private let storeKitService: any StoreKitServicing
    private let apiClient: any APIClientProtocol
    private let store: KeyValueStore
    private let storeKitConfig: StoreKitConfig
    private let log = AppLog(category: .billing)

    /// The account's memory of permanently rejected Apple transactions (CL-051),
    /// persisted in the same account-scoped `store` as the entitlement cache and
    /// handed to the StoreKit service at construction, so its automatic paths
    /// (the `Transaction.updates` listener and this service's reconciliation)
    /// never re-post a transaction the server will never accept.
    public let rejectionMemory: PermanentRejectionStore

    private let tasks = Mutex(EntitlementServiceTasks())
    private var lifecycleState: EntitlementServiceLifecycleState = .idle
    private var stateBeforePause: EntitlementServiceLifecycleState = .idle
    private var lifecycleGeneration = 0
    private var storeKitListenerStartCount = 0
    private var foregroundListenerStartCount = 0
    private var refreshTaskStartCount = 0

    // MARK: - Init

    /// Creates an `EntitlementService`.
    ///
    /// The initializer synchronously warms from the local cache so that
    /// offline reads return a useful state before the first network round-trip.
    /// Call ``start()`` once at app startup to begin background listeners and
    /// trigger an initial refresh.
    ///
    /// - Parameters:
    ///   - storeKitService: The StoreKit 2 service.
    ///   - apiClient: The authenticated API client.
    ///   - storeKitConfig: The StoreKit product ID configuration.
    ///   - store: Key-value store for the offline entitlement cache.
    ///   - now: Injected wall-clock provider (NET-02 pattern). Defaults to the
    ///     system clock; tests inject a fixed instant so the offline lease can be
    ///     evaluated deterministically with no sleeps.
    public init(
        storeKitService: any StoreKitServicing,
        apiClient: any APIClientProtocol,
        storeKitConfig: StoreKitConfig,
        store: KeyValueStore = KeyValueStore(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storeKitService = storeKitService
        self.apiClient = apiClient
        self.storeKitConfig = storeKitConfig
        self.store = store
        self.now = now
        self.leaseStore = EntitlementLeaseStore(store: store)
        self.rejectionMemory = PermanentRejectionStore(store: store)
        // Warm from cache — offline reads work before the first network fetch.
        self.backendEntitlement = store.value(Entitlement.self, forKey: Self.cacheKey)
        // Load the account-scoped lease sidecar and advance the monotonic
        // high-water mark for this launch so a later clock rollback cannot extend
        // the lease.
        self.leaseState = leaseStore.load() ?? EntitlementLeaseRecord()
        bumpHighWaterMark()
        updateDerivedState()
        storeKitService.adoptRejectionMemory(rejectionMemory)
    }

    /// Convenience initializer for use when StoreKit config isn't needed.
    /// The reconciler will have no known product IDs and will skip Apple verification.
    public convenience init(
        storeKitService: any StoreKitServicing,
        apiClient: any APIClientProtocol,
        store: KeyValueStore = KeyValueStore(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            storeKitService: storeKitService,
            apiClient: apiClient,
            storeKitConfig: StoreKitConfig(monthlyProductID: "", annualProductID: ""),
            store: store,
            now: now
        )
    }

    nonisolated deinit {
        tasks.withLock { handles in
            handles.takeAll().forEach { $0.cancel() }
        }
    }

    var lifecycleSnapshotForTesting: EntitlementServiceLifecycleSnapshot {
        EntitlementServiceLifecycleSnapshot(
            state: lifecycleState,
            storeKitListenerStartCount: storeKitListenerStartCount,
            foregroundListenerStartCount: foregroundListenerStartCount,
            refreshTaskStartCount: refreshTaskStartCount,
            hasStoreKitListener: tasks.withLock { $0.storeKitListener != nil }
        )
    }

    // MARK: - Plan detail accessors

    /// The end of the current billing period; `nil` when not on a Pro plan.
    ///
    /// Parses the server's ISO-8601 string (with or without fractional seconds).
    public var currentPeriodEnd: Date? {
        guard let str = backendEntitlement?.currentPeriodEnd else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: str) { return d }
        return ISO8601DateFormatter().date(from: str)
    }

    /// `true` when the Pro subscription is set to cancel at period end; `nil` when not on Pro.
    public var cancelAtPeriodEnd: Bool? { backendEntitlement?.cancelAtPeriodEnd }

    /// The cached server entitlement while the offline lease honors it at this
    /// instant (evaluated live against the injected clock, CF2-019); `nil` before
    /// any answer or once the lease has expired. Seeds the Subscription screen's
    /// first frame (CL-049, invariant 7).
    public var honoredEntitlement: Entitlement? {
        guard let backendEntitlement else { return nil }
        let verdict = leasePolicy.evaluate(
            lastVerifiedAt: leaseState.lastVerifiedAt,
            highWaterMark: leaseState.highWaterMark,
            now: now()
        ).verdict
        return verdict == .honored ? backendEntitlement : nil
    }

    // MARK: - Lifecycle

    /// Starts background listeners and triggers an initial refresh.
    ///
    /// Call once at app startup (composition root). Idempotent — safe to call
    /// again after the app re-enters the foreground.
    public func start() {
        guard lifecycleState == .idle else { return }
        lifecycleState = .running
        startStoreKitListener()
        startForegroundListener()
        startRefreshTask()
    }

    /// Reversibly quiesces listeners and refresh work while retaining account state.
    public func pause() async {
        guard lifecycleState == .idle || lifecycleState == .running else { return }
        stateBeforePause = lifecycleState
        lifecycleState = .paused
        lifecycleGeneration &+= 1
        let retainedTasks = cancelTasks()
        await storeKitService.pause()
        await awaitTasks(retainedTasks)
    }

    /// Resumes this same instance after a failed sign-out attempt.
    public func resume() async {
        guard lifecycleState == .paused else { return }
        let generation = lifecycleGeneration
        let targetState = stateBeforePause
        await storeKitService.resume()
        guard lifecycleState == .paused, lifecycleGeneration == generation else { return }
        lifecycleGeneration &+= 1
        lifecycleState = targetState
        guard targetState == .running else { return }
        startStoreKitListener()
        startForegroundListener()
        startRefreshTask()
    }

    /// Permanently stops account-bound work and clears only in-memory authority.
    /// Account-scoped durable cache data remains available to the same account.
    public func stop() async {
        guard lifecycleState != .stopped else { return }
        lifecycleState = .stopped
        lifecycleGeneration &+= 1
        let retainedTasks = cancelTasks()
        await storeKitService.stop()
        await awaitTasks(retainedTasks)
        backendEntitlement = nil
        storeKitStatus = .unknown
        updateDerivedState()
    }

    // MARK: - Refresh

    /// Refreshes entitlement state from both the backend and StoreKit,
    /// then runs cross-platform reconciliation.
    ///
    /// On success, updates `isPro`, `planAuthority`, `proSource`, and the offline cache.
    /// On failure, keeps the last known state to avoid flickering.
    ///
    /// Reconciliation: if StoreKit shows an active Apple subscription the backend
    /// hasn't reflected (e.g. a renewal), this method re-verifies the transaction
    /// with the backend and re-fetches the entitlement.
    ///
    /// Public so callers (e.g., post-purchase flow) can trigger an explicit
    /// refresh without waiting for the next background cycle.
    public func refresh() async {
        let generation = lifecycleGeneration
        guard acceptsWork(generation: generation) else { return }
        await fetchBackendEntitlement(generation: generation)
        guard acceptsWork(generation: generation) else { return }
        await fetchStoreKitStatus(generation: generation)
        guard acceptsWork(generation: generation) else { return }
        await reconcileAndVerifyIfNeeded(generation: generation)
    }

    // MARK: - Private fetch

    private func fetchBackendEntitlement(generation: Int) async {
        do {
            let response: EntitlementResponse = try await apiClient.send(Endpoints.getEntitlements())
            guard acceptsWork(generation: generation) else { return }
            backendEntitlement = response.entitlement
            // Server contact succeeded — stamp fresh authority before deriving state.
            recordAuthorityVerified()
            updateDerivedState()
            try? store.set(response.entitlement, forKey: Self.cacheKey)
        } catch where error.isCancellation {
            return
        } catch {
            log.warning("EntitlementService: backend entitlement fetch failed")
        }
    }

    private func fetchStoreKitStatus(generation: Int) async {
        do {
            let status = try await storeKitService.currentSubscriptionStatus()
            guard acceptsWork(generation: generation) else { return }
            storeKitStatus = status
            updateDerivedState()
        } catch where error.isCancellation {
            return
        } catch StoreKitServiceError.inactive {
            return
        } catch {
            log.warning("EntitlementService: StoreKit status fetch failed")
        }
    }

    // MARK: - Cross-platform reconciliation (P4.7)

    /// Runs the reconciler and triggers Apple transaction verification if needed.
    ///
    /// Called as the last step of every `refresh()`. When the reconciler detects
    /// that StoreKit shows an active Apple subscription the backend hasn't processed
    /// (most commonly: a renewal that arrived before the server webhook fired),
    /// this method re-verifies the transaction and re-fetches the backend entitlement.
    private func reconcileAndVerifyIfNeeded(generation: Int) async {
        guard acceptsWork(generation: generation) else { return }
        guard let backend = backendEntitlement else { return }

        let action = reconciler.reconcile(
            backend: backend,
            storeKitActiveProductIds: storeKitStatus.activeProductIds,
            storeKitLatestExpiryDate: storeKitStatus.latestExpiryDate,
            backendPeriodEndDate: currentPeriodEnd,
            knownAppleProductIds: storeKitConfig.allProductIDs
        )

        guard case .triggerAppleVerify = action else { return }

        log.info("EntitlementService: reconciler triggered Apple verify")
        do {
            // An automatic pass: transactions in `rejectionMemory` are skipped by
            // the StoreKit service (never posted, never finished).
            let outcomes = try await storeKitService.verifyCurrentEntitlements()
            guard acceptsWork(generation: generation) else { return }
            if outcomes.contains(where: { if case .accepted = $0.result { return false }; return true }) {
                log.info("EntitlementService: some Apple transactions were not accepted by the server")
            }
            // Re-fetch the backend entitlement to reflect the newly processed transaction.
            await fetchBackendEntitlement(generation: generation)
        } catch where error.isCancellation {
            return
        } catch StoreKitServiceError.inactive {
            return
        } catch {
            log.warning("EntitlementService: Apple verification reconciliation failed")
        }
    }

    // MARK: - Listeners

    private func startStoreKitListener() {
        guard lifecycleState == .running,
              tasks.withLock({ $0.storeKitListener == nil }) else { return }
        let stream = storeKitService.entitlementChanges
        storeKitListenerStartCount += 1
        let task = Task { [weak self] in
            for await _ in stream {
                guard !Task.isCancelled else { return }
                await self?.refresh()
            }
        }
        tasks.withLock { $0.storeKitListener = task }
    }

    private func startForegroundListener() {
        guard lifecycleState == .running,
              tasks.withLock({ $0.foregroundListener == nil }) else { return }
        #if canImport(UIKit)
        foregroundListenerStartCount += 1
        let task = Task { [weak self] in
            let notifications = NotificationCenter.default.notifications(
                named: UIApplication.didBecomeActiveNotification
            )
            for await _ in notifications {
                guard !Task.isCancelled else { return }
                await self?.refresh()
            }
        }
        tasks.withLock { $0.foregroundListener = task }
        #endif
    }

    private func startRefreshTask() {
        guard lifecycleState == .running,
              tasks.withLock({ $0.refresh == nil }) else { return }
        refreshTaskStartCount += 1
        let generation = lifecycleGeneration
        let task = Task { [weak self] in
            guard let self, self.acceptsWork(generation: generation) else { return }
            await self.refresh()
        }
        tasks.withLock { $0.refresh = task }
    }

    private func cancelTasks() -> [Task<Void, Never>] {
        let retainedTasks = tasks.withLock { $0.takeAll() }
        retainedTasks.forEach { $0.cancel() }
        return retainedTasks
    }

    private func awaitTasks(_ retainedTasks: [Task<Void, Never>]) async {
        for task in retainedTasks {
            await task.value
        }
    }

    private func acceptsWork(generation: Int) -> Bool {
        generation == lifecycleGeneration &&
            lifecycleState != .paused && lifecycleState != .stopped
    }

    // MARK: - Offline lease (CF2-019)

    /// Records that the server just confirmed authority: stamps `lastVerifiedAt`
    /// to the current instant and advances the monotonic high-water mark, then
    /// persists the account-scoped sidecar.
    private func recordAuthorityVerified() {
        let instant = now()
        leaseState.lastVerifiedAt = instant
        leaseState.highWaterMark = max(leaseState.highWaterMark ?? instant, instant)
        leaseStore.save(leaseState)
    }

    /// Advances and persists the monotonic high-water mark to the current instant
    /// when there is an established lease to protect. Called at launch so a later
    /// backward clock jump cannot make a stale verification look recent.
    private func bumpHighWaterMark() {
        guard leaseState.lastVerifiedAt != nil || leaseState.highWaterMark != nil else { return }
        let instant = now()
        let bumped = max(leaseState.highWaterMark ?? instant, instant)
        guard bumped != leaseState.highWaterMark else { return }
        leaseState.highWaterMark = bumped
        leaseStore.save(leaseState)
    }

    // MARK: - Derived state

    private func updateDerivedState() {
        // Evaluate the offline lease against the injected clock. The high-water
        // mark makes a backward clock jump unable to extend the lease.
        let evaluation = leasePolicy.evaluate(
            lastVerifiedAt: leaseState.lastVerifiedAt,
            highWaterMark: leaseState.highWaterMark,
            now: now()
        )
        entitlementAuthorityHonored = evaluation.verdict == .honored

        let backendIsPro = backendEntitlement.map(EntitlementEvaluator().isPro) ?? false
        // The lease only ever NARROWS: an expired/unknown authority degrades the
        // presentation to unentitled without granting anything the server had not
        // already granted. Server authority is preserved — this never grants beyond
        // the last server-verified state.
        let newIsPro = backendIsPro && entitlementAuthorityHonored
        let newPlanAuthority = Self.planAuthority(
            for: entitlementAuthorityHonored ? backendEntitlement : nil
        )
        let newIsAwaitingBackendVerification = storeKitStatus.isPro && !backendIsPro
        let newProSource = backendEntitlement?.proSource
        if isPro != newIsPro { isPro = newIsPro }
        if planAuthority != newPlanAuthority { planAuthority = newPlanAuthority }
        if isAwaitingBackendVerification != newIsAwaitingBackendVerification {
            isAwaitingBackendVerification = newIsAwaitingBackendVerification
        }
        if proSource != newProSource { proSource = newProSource }
    }

    /// The plan authority for an honored server entitlement (`nil`: none honored).
    /// A plan this client does not recognise is ``EntitlementPlanAuthority/unknown``,
    /// never Free (V2-02, OWNER_DECISIONS §H), and never grants Pro.
    nonisolated static func planAuthority(for honored: Entitlement?) -> EntitlementPlanAuthority {
        guard let honored else { return .unknown }
        switch honored.plan {
        case .pro:
            return .pro(isActive: honored.proStatus != "past_due")
        case .free:
            return .free(remainingFreeStarts: honored.remainingFreeStarts)
        case .unknown:
            return .unknown
        }
    }
}
