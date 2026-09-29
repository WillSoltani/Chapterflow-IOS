import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "repository")

// MARK: - Cache keys

private enum CacheKey {
    static let dashboard = "engagement.dashboard"
    static let streak = "engagement.streak"
    static let progress = "engagement.progress"
    static let badges = "engagement.badges"
    static let flowPoints = "engagement.flowPoints"
    static let shop = "engagement.shop"
    static let tier = "engagement.tier"
}

// MARK: - Shared app-state publishing

/// Where the App Group snapshot goes.
///
/// The production implementation is ``SharedStateWriter/shared`` and it is the
/// only one the app composes: one process, one App Group, one erase seal. The
/// protocol exists so this repository states the narrow contract it actually
/// uses, and so a test can observe what was published without writing into the
/// device's real group.
public protocol SharedAppStatePublishing: Sendable {
    /// Publishes `snapshot`; the write commits under `seal` at flush time.
    func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async
    /// Publishes `snapshot` without the debounce and returns once its write has
    /// committed under `seal`, or was refused — for a background deadline.
    func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async
    /// Writes only the goal, and today's progress only when it was measured.
    func updateGoalState(goalMinutes: Int, progressMinutes: Int?, seal: (any SharedStateWriteSeal)?) async
}

extension SharedStateWriter: SharedAppStatePublishing {
    public func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        await publishImmediately(snapshot, seal: seal)
    }
}

// MARK: - EngagementRepository

/// The single read path for all engagement data: dashboard, streak, flow-points, tier, badges, and shop.
///
/// P5.2–P5.13 depend on this actor to access the endpoints it aggregates:
/// - `GET /book/me/dashboard`
/// - `GET /book/me/streak`
/// - `GET /book/me/progress`
/// - `GET /book/me/badges`
/// - `GET /book/me/flow-points` (P5.4 — balance, ledger, equipped cosmetics)
/// - `GET /book/me/shop` (P5.4 — rewards and cosmetics catalogue)
/// - `POST /book/me/flow-points/redeem` (P5.4 — buy/equip)
///
/// ### Cache strategy
/// Every fetch checks an in-memory store first (fast, session-scoped), then a
/// `CachedKeyValue` row in SwiftData (durable, survives restarts). Stale in-memory
/// entries fall back to disk. When the network is unavailable the cached value is
/// returned; callers receive an `AppError.offline` only when no cache exists.
public actor EngagementRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    private let modelContainer: ModelContainer?

    // MARK: The session binding
    //
    // The composition root binds one engagement repository to exactly one
    // account: the goal store whose value belongs in that account's App Group
    // snapshot, and the permit that closes when that account's session ends.
    // Both are stated publicly because they are the contract the composition
    // root owes — a repository silently built with neither would read every
    // endpoint correctly and publish for nobody, or worse, for whoever wrote
    // the process-global store last.

    /// THIS account's daily-goal store — the only goal that belongs in THIS
    /// account's App Group snapshot.
    ///
    /// `nil` means the repository was built without one: a preview, or a unit
    /// test of the read paths. It then publishes NOTHING (see
    /// ``publishSharedState(from:)``). The process-global
    /// `DailyGoalStore.shared` is deliberately not a fallback — reaching for it
    /// is exactly how one account's goal ends up in another account's snapshot
    /// (the WP-ID-01A defect class), and a producer that cannot say whose goal
    /// it holds must not write one at all.
    public nonisolated let dailyGoalStore: DailyGoalStore?

    /// The session boundary. Work measured for one account must not publish
    /// into the next one, and a snapshot can be resolved from cache long after
    /// the session that asked for it ended.
    public nonisolated let workPermit: SessionWorkPermit

    /// The App Group snapshot this repository publishes into.
    private let sharedState: any SharedAppStatePublishing

    // MARK: In-memory layer

    private struct MemEntry<T: Sendable> {
        let value: T
        let storedAt: Date
        func isStale(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(storedAt) >= ttl
        }
    }

    private var memDashboard: MemEntry<Dashboard>?
    private var memStreak: MemEntry<StreakState>?
    private var memProgress: MemEntry<[ProgressOverviewItem]>?
    private var memBadges: MemEntry<[BadgeItem]>?
    private var memFlowPoints: MemEntry<FlowPointsResponse>?
    private var memShop: MemEntry<ShopResponse>?
    private var memTier: MemEntry<TierState>?
    private var memDueReviewTotal: MemEntry<Int>?

    // TTLs
    private let dashboardTTL: TimeInterval = 5 * 60
    private let streakTTL: TimeInterval = 10 * 60
    private let progressTTL: TimeInterval = 5 * 60
    private let badgesTTL: TimeInterval = 10 * 60
    private let flowPointsTTL: TimeInterval = 2 * 60
    private let shopTTL: TimeInterval = 5 * 60
    private let tierTTL: TimeInterval = 5 * 60
    private let dueReviewTotalTTL: TimeInterval = 2 * 60

    /// Decides which server day is "today" for the goal progress the snapshot
    /// states — the same decision the Daily Goal screen makes.
    private let readingDayClock: ReadingDayClock

    // MARK: Init

    /// - Parameters:
    ///   - dailyGoalStore: this account's goal store, from the session graph.
    ///     Omitting it means this repository publishes no App Group snapshot —
    ///     see the property's documentation for why that is the honest default
    ///     rather than the process-global store.
    ///   - sharedState: where the snapshot goes. Production composes
    ///     `SharedStateWriter.shared`, the one writer the erase seal covers.
    ///   - workPermit: this session's permit. Once it is quiesced or
    ///     invalidated nothing more is published for this account.
    ///   - readingDayClock: which server day is "today" (``ReadingDayClock``).
    public init(
        apiClient: some APIClientProtocol,
        modelContainer: ModelContainer? = nil,
        dailyGoalStore: DailyGoalStore? = nil,
        sharedState: any SharedAppStatePublishing = SharedStateWriter.shared,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        readingDayClock: ReadingDayClock = .system
    ) {
        self.apiClient = apiClient
        self.modelContainer = modelContainer
        self.dailyGoalStore = dailyGoalStore
        self.sharedState = sharedState
        self.workPermit = workPermit
        self.readingDayClock = readingDayClock
    }

    // MARK: - Public: Aggregate fetch

    /// Fetches all three engagement resources in parallel.
    ///
    /// Uses cached values when available unless `forceRefresh` is `true`.
    /// Falls back to on-disk cache when the network is unavailable.
    ///
    /// On success, publishes a ``SharedAppStateSnapshot`` to the App Group via
    /// ``SharedAppStatePublishing`` so widgets and extensions see fresh data
    /// immediately — but only when this repository was composed with an
    /// account-scoped goal store and its session permit is still open.
    ///
    /// - Parameter window: the background time a publish must land inside
    ///   (W0-ENGAGE02, invariant 9). With one, the snapshot is written without
    ///   the debounce and this returns once the write has committed — or not at
    ///   all, if `window` closed first: a write can never start after it.
    public func fetchDashboardSnapshot(
        forceRefresh: Bool = false,
        publishWithin window: SessionWorkPermit? = nil
    ) async throws -> DashboardSnapshot {
        async let d = fetchDashboard(forceRefresh: forceRefresh)
        async let s = fetchStreak(forceRefresh: forceRefresh)
        async let p = fetchProgress(forceRefresh: forceRefresh)
        async let due = fetchDueReviewTotal(forceRefresh: forceRefresh)
        let result = try await DashboardSnapshot(dashboard: d, streak: s, progress: p, dueReviewTotal: due)
        await publishSharedState(from: result, within: window)
        return result
    }

    /// The server's TOTAL due-card count (`GET /book/me/reviews?mode=stats`),
    /// or `nil` when it could not be read — unknown, never a page length and
    /// never 0. Only an answer is cached; a failure is asked again next time.
    public func fetchDueReviewTotal(forceRefresh: Bool = false) async -> Int? {
        if !forceRefresh, let entry = memDueReviewTotal, !entry.isStale(ttl: dueReviewTotalTTL) {
            return entry.value
        }
        guard let resp: ReviewStatsResponse = try? await apiClient.send(Endpoints.getReviewStats()),
              resp.stats.dueCards >= 0 else { return nil }
        memDueReviewTotal = MemEntry(value: resp.stats.dueCards, storedAt: Date())
        return resp.stats.dueCards
    }

    // MARK: - Public: Individual fetches

    public func fetchDashboard(forceRefresh: Bool = false) async throws -> Dashboard {
        if !forceRefresh, let entry = memDashboard, !entry.isStale(ttl: dashboardTTL) {
            return entry.value
        }
        do {
            let resp: DashboardResponse = try await apiClient.send(Endpoints.getDashboard())
            // Stamped with the server day it answered on, and cached WITH that
            // stamp: offline tomorrow, this answer says nothing about tomorrow.
            let value = resp.dashboard.answered(onDayKey: readingDayClock.today().serverKey)
            memDashboard = MemEntry(value: value, storedAt: Date())
            persistToDisk(key: CacheKey.dashboard, encodable: DashboardResponse(dashboard: value))
            return value
        } catch AppError.offline {
            if let cached: DashboardResponse = loadFromDisk(key: CacheKey.dashboard) {
                memDashboard = MemEntry(value: cached.dashboard, storedAt: Date())
                return cached.dashboard
            }
            if let entry = memDashboard { return entry.value }
            throw AppError.offline
        }
    }

    public func fetchStreak(forceRefresh: Bool = false) async throws -> StreakState {
        if !forceRefresh, let entry = memStreak, !entry.isStale(ttl: streakTTL) {
            return entry.value
        }
        do {
            let resp: StreakResponse = try await apiClient.send(Endpoints.getStreak())
            let value = resp.streak
            memStreak = MemEntry(value: value, storedAt: Date())
            persistToDisk(key: CacheKey.streak, encodable: resp)
            return value
        } catch AppError.offline {
            if let cached: StreakResponse = loadFromDisk(key: CacheKey.streak) {
                memStreak = MemEntry(value: cached.streak, storedAt: Date())
                return cached.streak
            }
            if let entry = memStreak { return entry.value }
            throw AppError.offline
        }
    }

    public func fetchProgress(forceRefresh: Bool = false) async throws -> [ProgressOverviewItem] {
        if !forceRefresh, let entry = memProgress, !entry.isStale(ttl: progressTTL) {
            return entry.value
        }
        do {
            let resp: ProgressOverviewResponse = try await apiClient.send(Endpoints.getProgressOverview())
            let value = resp.progress
            memProgress = MemEntry(value: value, storedAt: Date())
            persistToDisk(key: CacheKey.progress, encodable: resp)
            return value
        } catch AppError.offline {
            if let cached: ProgressOverviewResponse = loadFromDisk(key: CacheKey.progress) {
                memProgress = MemEntry(value: cached.progress, storedAt: Date())
                return cached.progress
            }
            if let entry = memProgress { return entry.value }
            throw AppError.offline
        }
    }

    // MARK: - Public: Badges

    public func fetchBadges(forceRefresh: Bool = false) async throws -> [BadgeItem] {
        if !forceRefresh, let entry = memBadges, !entry.isStale(ttl: badgesTTL) {
            return entry.value
        }
        do {
            let resp: BadgesResponse = try await apiClient.send(Endpoints.getBadges())
            let value = resp.badges
            memBadges = MemEntry(value: value, storedAt: Date())
            persistToDisk(key: CacheKey.badges, encodable: resp)
            return value
        } catch AppError.offline {
            if let cached: BadgesResponse = loadFromDisk(key: CacheKey.badges) {
                memBadges = MemEntry(value: cached.badges, storedAt: Date())
                return cached.badges
            }
            if let entry = memBadges { return entry.value }
            throw AppError.offline
        }
    }

    // MARK: - Public: Flow Points

    /// Fetches the detailed flow-points state: balance, transaction ledger, and equipped cosmetics.
    ///
    /// Uses a 2-minute in-memory TTL; falls back to disk cache when offline.
    public func fetchFlowPoints(forceRefresh: Bool = false) async throws -> FlowPointsResponse {
        if !forceRefresh, let entry = memFlowPoints, !entry.isStale(ttl: flowPointsTTL) {
            return entry.value
        }
        do {
            let resp: FlowPointsResponse = try await apiClient.send(Endpoints.getFlowPoints())
            memFlowPoints = MemEntry(value: resp, storedAt: Date())
            persistToDisk(key: CacheKey.flowPoints, encodable: resp)
            return resp
        } catch AppError.offline {
            if let cached: FlowPointsResponse = loadFromDisk(key: CacheKey.flowPoints) {
                memFlowPoints = MemEntry(value: cached, storedAt: Date())
                return cached
            }
            if let entry = memFlowPoints { return entry.value }
            throw AppError.offline
        }
    }

    // MARK: - Public: Shop

    /// Fetches the shop catalogue of rewards and cosmetics.
    ///
    /// Uses a 5-minute in-memory TTL; falls back to disk cache when offline.
    public func fetchShop(forceRefresh: Bool = false) async throws -> ShopResponse {
        if !forceRefresh, let entry = memShop, !entry.isStale(ttl: shopTTL) {
            return entry.value
        }
        do {
            let resp: ShopResponse = try await apiClient.send(Endpoints.getShop())
            memShop = MemEntry(value: resp, storedAt: Date())
            persistToDisk(key: CacheKey.shop, encodable: resp)
            return resp
        } catch AppError.offline {
            if let cached: ShopResponse = loadFromDisk(key: CacheKey.shop) {
                memShop = MemEntry(value: cached, storedAt: Date())
                return cached
            }
            if let entry = memShop { return entry.value }
            throw AppError.offline
        }
    }

    // MARK: - Public: Tier

    /// Fetches the user's current tier state from `POST /book/me/tier`.
    ///
    /// The server evaluates the user's metrics and returns the full tier breakdown.
    /// When `recentlyPromoted` is `true` in the response, the caller should fire
    /// a `.tierUp` celebration through `CelebrationPresenter`.
    ///
    /// Results are cached for 5 minutes; force-refresh to pick up promotion events.
    public func fetchTier(forceRefresh: Bool = false) async throws -> TierState {
        if !forceRefresh, let entry = memTier, !entry.isStale(ttl: tierTTL) {
            return entry.value
        }
        do {
            let endpoint = try Endpoints.postTier()
            let resp: TierResponse = try await apiClient.send(endpoint)
            let value = resp.tier
            memTier = MemEntry(value: value, storedAt: Date())
            persistToDisk(key: CacheKey.tier, encodable: resp)
            return value
        } catch AppError.offline {
            if let cached: TierResponse = loadFromDisk(key: CacheKey.tier) {
                memTier = MemEntry(value: cached.tier, storedAt: Date())
                return cached.tier
            }
            if let entry = memTier { return entry.value }
            throw AppError.offline
        }
    }

    // MARK: - Public: Redeem

    /// Redeems a shop item (buy or equip).
    ///
    /// - Parameters:
    ///   - itemId: The shop item to act on.
    ///   - action: `nil` = buy (costs flow points); `"equip"` = activate an
    ///     already-owned cosmetic (no cost). The server is authoritative.
    ///
    /// On success, both the flow-points and shop caches are invalidated so the
    /// next fetch reflects the server's updated state.
    public func redeemItem(itemId: String, action: String?) async throws -> RedeemFlowPointsResponse {
        let endpoint = try Endpoints.redeemFlowPoints(itemId: itemId, action: action)
        let response: RedeemFlowPointsResponse = try await apiClient.send(endpoint)
        // Invalidate caches so the next fetch gets fresh ownership + balance data.
        memFlowPoints = nil
        memShop = nil
        return response
    }

    // MARK: - Public: Accessors derived from last-known state

    public var currentDashboard: Dashboard? { memDashboard?.value }
    public var currentStreak: StreakState? { memStreak?.value }
    public var currentProgress: [ProgressOverviewItem]? { memProgress?.value }
    public var currentBadges: [BadgeItem]? { memBadges?.value }

    public var flowPointsBalance: Int? { memDashboard?.value.flowPoints }
    public var tier: String? { memDashboard?.value.tier }
    public var tierProgress: Double? { memDashboard?.value.tierProgress }

    /// The cosmetics currently equipped by the user, from the most recent flow-points fetch.
    ///
    /// `nil` before the first successful `fetchFlowPoints` call.
    /// Profile and Reader features read this to apply active themes and frames.
    public var currentEquippedCosmetics: EquippedCosmetics? { memFlowPoints?.value.equippedCosmetics }

    // MARK: - Loop-completion refresh

    /// Force-refreshes streak, dashboard, and progress after a quiz pass.
    ///
    /// The server updates these values server-side as part of the quiz-pass pipeline;
    /// this call pulls the fresh state so the UI reflects the new streak, flow-points,
    /// and tier immediately after the loop-completion celebration.
    ///
    /// Returns the refreshed snapshot, or throws if the network is unavailable and
    /// no cached data exists.
    public func refreshAfterLoopComplete() async throws -> DashboardSnapshot {
        return try await fetchDashboardSnapshot(forceRefresh: true)
    }

    // MARK: - Cache invalidation

    public func invalidateAll() {
        memDashboard = nil
        memStreak = nil
        memProgress = nil
        memBadges = nil
        memFlowPoints = nil
        memShop = nil
        memTier = nil
        memDueReviewTotal = nil
    }

    // MARK: - Disk cache helpers (run on actor executor)

    private func persistToDisk<T: Encodable>(key: String, encodable: T) {
        guard let container = modelContainer else { return }
        guard let data = try? JSONCoding.encoder.encode(encodable),
              let json = String(data: data, encoding: .utf8) else { return }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        if let existing = (try? context.fetch(descriptor))?.first {
            existing.value = json
            existing.updatedAt = Date()
        } else {
            context.insert(CachedKeyValue(key: key, value: json))
        }
        do {
            try context.save()
        } catch {
            log.warning("Engagement cache write failed for key '\(key)': \(error)")
        }
    }

    private func loadFromDisk<T: Decodable>(key: String) -> T? {
        guard let container = modelContainer else { return nil }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first else { return nil }
        guard let data = entry.value.data(using: .utf8) else { return nil }
        return try? JSONCoding.decoder.decode(T.self, from: data)
    }

    // MARK: - Shared state publishing (P8.0)

    /// Builds a ``SharedAppStateSnapshot`` from a freshly-fetched ``DashboardSnapshot``
    /// and publishes it to the App Group via ``SharedStateWriter``.
    ///
    /// Every field is a value the server confirmed for THIS account, or is
    /// named in `unknownFields` (W0-ENGAGE02, invariant 5):
    /// - streak ← `/me/streak`;
    /// - goal ← this account's ``dailyGoalStore``;
    /// - today's minutes ← `readingDays` for the server day ``ReadingDayClock``
    ///   calls today, or unknown;
    /// - due reviews ← the `mode=stats` TOTAL, or unknown;
    /// - continue-reading ← unknown: the deployed aggregate carries no
    ///   continue book, and its `progress` rows name no title or cover, so no
    ///   card can be derived without guessing.
    private func publishSharedState(from snapshot: DashboardSnapshot, within window: SessionWorkPermit?) async {
        // Whose goal is this? Without an account-scoped store there is no
        // truthful answer, so nothing is published rather than a value borrowed
        // from whichever account wrote the process-global store last.
        guard let dailyGoalStore else { return }
        // The session boundary. A snapshot resolved from cache after this
        // account's scope ended must not be written into the App Group that the
        // NEXT account's widgets and Live Activity read (AGENTS §9) — checked
        // here, and again by the writer when it actually writes.
        guard let ticket = try? workPermit.begin() else { return }
        let atRisk = computeStreakAtRisk(streak: snapshot.streak)
        let todayMinutes = readingDayClock.today().minutes(in: snapshot.dashboard)
        var unknown: Set<SharedAppStateUnknownField> = [.continueReading]
        if todayMinutes == nil { unknown.insert(.goalProgressMinutes) }
        if snapshot.dueReviewTotal == nil { unknown.insert(.dueReviewCount) }

        let appState = SharedAppStateSnapshot(
            streakDays: snapshot.streak.currentStreak,
            longestStreak: snapshot.streak.longestStreak,
            streakShieldsHeld: snapshot.streak.streakShieldsHeld,
            streakAtRisk: atRisk,
            dueReviewCount: snapshot.dueReviewTotal ?? 0,
            dailyGoalMinutes: dailyGoalStore.dailyGoalMinutes,
            goalProgressMinutes: todayMinutes ?? 0,
            lastUpdated: readingDayClock.now(),
            unknownFields: unknown
        )
        let seal = SessionPermitWriteSeal(permit: workPermit, ticket: ticket)
        guard let window else { return await sharedState.publish(appState, seal: seal) }
        guard let windowTicket = try? window.begin() else { return }
        let windowed = WindowedWriteSeal(session: seal, window: SessionPermitWriteSeal(permit: window, ticket: windowTicket))
        await sharedState.publishNow(appState, seal: windowed)
    }

    private func computeStreakAtRisk(streak: StreakState) -> Bool {
        guard streak.currentStreak > 0 else { return false }
        let today = isoDateString(from: Calendar.current.startOfDay(for: Date()))
        if let last = streak.lastActivityDate, last >= today { return false }
        return Calendar.current.component(.hour, from: Date()) >= 20
    }

    private func isoDateString(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
