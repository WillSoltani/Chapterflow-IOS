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
/// - `GET /book/me/flow-points` (balance, ledger, rewards)
/// - `GET /book/me/shop` (the cosmetics catalogue)
/// - `POST /book/me/shop` (buy a cosmetic) and `POST /book/me/flow-points/redeem` (claim a reward)
///
/// ### Cache strategy (CL-111)
/// Every fetch checks an in-memory store first (fast, session-scoped), then a
/// `CachedKeyValue` row in SwiftData (durable, survives restarts). When the
/// network is unavailable the newest cached value is returned; callers receive
/// `AppError.offline` only when no cache exists. A cached value is never
/// passed off as fresh: the `read*` methods return it as an ``EngagementRead``
/// carrying the time the SERVER answered and `isFromCache`, and the offline
/// arm keeps that original time instead of re-stamping it (which used to make
/// a days-old value look fresh and skip the next refresh).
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

    private struct MemEntry<T: Sendable>: Sendable {
        let value: T
        /// When the server produced `value`. A cache read never re-stamps it.
        let storedAt: Date
        func isStale(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(storedAt) >= ttl
        }
    }

    private var memDashboard: MemEntry<Dashboard>?
    private var memProgress: MemEntry<[ProgressOverviewItem]>?
    private var memDueReviewTotal: MemEntry<Int>?
    /// Streak, badges, flow points, shop and tier, keyed by ``CacheKey``; each
    /// holds a `MemEntry` of that route's response type (see ``read(_:ttl:forceRefresh:fetch:)``).
    private var memory: [String: any Sendable] = [:]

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
            // The cached answer keeps the time the server gave it (CL-111).
            if let cached: MemEntry<DashboardResponse> = loadEntryFromDisk(key: CacheKey.dashboard) {
                memDashboard = MemEntry(value: cached.value.dashboard, storedAt: cached.storedAt)
                return cached.value.dashboard
            }
            if let entry = memDashboard { return entry.value }
            throw AppError.offline
        }
    }

    public func fetchStreak(forceRefresh: Bool = false) async throws -> StreakState {
        try await readStreak(forceRefresh: forceRefresh).value
    }

    /// The streak with when the server answered and whether it came from cache.
    public func readStreak(forceRefresh: Bool = false) async throws -> EngagementRead<StreakState> {
        try await read(CacheKey.streak, ttl: streakTTL, forceRefresh: forceRefresh) { () async throws -> StreakResponse in
            try await self.apiClient.send(Endpoints.getStreak())
        }.map(\.streak)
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
            if let cached: MemEntry<ProgressOverviewResponse> = loadEntryFromDisk(key: CacheKey.progress) {
                memProgress = MemEntry(value: cached.value.progress, storedAt: cached.storedAt)
                return cached.value.progress
            }
            if let entry = memProgress { return entry.value }
            throw AppError.offline
        }
    }

    // MARK: - Public: Badges

    public func fetchBadges(forceRefresh: Bool = false) async throws -> [BadgeItem] {
        try await readBadges(forceRefresh: forceRefresh).value
    }

    /// The earned badges, named from ``BadgeCatalog`` (never by raw id), with
    /// when the server answered and whether they came from cache.
    public func readBadges(forceRefresh: Bool = false) async throws -> EngagementRead<[BadgeItem]> {
        try await read(CacheKey.badges, ttl: badgesTTL, forceRefresh: forceRefresh) { () async throws -> BadgesResponse in
            try await self.apiClient.send(Endpoints.getBadges())
        }.map { $0.badges.map { BadgeCatalog.named($0) } }
    }

    // MARK: - Public: Insight Points

    /// The balance, ledger and rewards (`GET /book/me/flow-points`).
    public func fetchFlowPoints(forceRefresh: Bool = false) async throws -> FlowPointsResponse {
        try await readFlowPoints(forceRefresh: forceRefresh).value
    }

    public func readFlowPoints(forceRefresh: Bool = false) async throws -> EngagementRead<FlowPointsResponse> {
        try await read(CacheKey.flowPoints, ttl: flowPointsTTL, forceRefresh: forceRefresh) {
            try await self.apiClient.send(Endpoints.getFlowPoints())
        }
    }

    // MARK: - Public: Shop

    /// The cosmetics catalogue (`GET /book/me/shop`).
    public func fetchShop(forceRefresh: Bool = false) async throws -> ShopResponse {
        try await readShop(forceRefresh: forceRefresh).value
    }

    public func readShop(forceRefresh: Bool = false) async throws -> EngagementRead<ShopResponse> {
        try await read(CacheKey.shop, ttl: shopTTL, forceRefresh: forceRefresh) {
            try await self.apiClient.send(Endpoints.getShop())
        }
    }

    // MARK: - Public: Tier

    /// The user's tier progress (`GET /book/me/tier`). The body carries no
    /// promotion flag: ``TierModel`` derives a promotion by comparing against
    /// this account's last celebrated tier.
    public func fetchTier(forceRefresh: Bool = false) async throws -> TierState {
        try await readTier(forceRefresh: forceRefresh).value
    }

    public func readTier(forceRefresh: Bool = false) async throws -> EngagementRead<TierState> {
        try await read(CacheKey.tier, ttl: tierTTL, forceRefresh: forceRefresh) { () async throws -> TierResponse in
            try await self.apiClient.send(Endpoints.postTier())
        }.map(\.tier)
    }

    // MARK: - Public: Spend

    /// Buys one cosmetic with `POST /book/me/shop {itemId}`. The answer's
    /// `balance` is the server's; the flow-points and shop caches are dropped
    /// so the next read asks the server again. Errors are thrown as mapped by
    /// the API client; ``ShopPurchaseOutcome/classify(_:)`` names them.
    public func purchaseShopItem(itemId: String) async throws -> ShopPurchaseResponse {
        // Whatever the outcome — including an unreadable 2xx or a dropped
        // connection, after which the points may have been spent — the cached
        // balance and shop are no longer the server's word.
        defer { invalidateSpend() }
        return try await apiClient.send(Endpoints.purchaseShopItem(itemId: itemId))
    }

    /// Claims a reward with `POST /book/me/flow-points/redeem {rewardId}`.
    /// iOS offers no reward today (``FlowPointsModel/rewardsOffered``, Q1); the
    /// wire is kept correct so enabling it is a one-line change.
    public func redeemReward(rewardId: String) async throws -> RedeemFlowPointsResponse {
        let response: RedeemFlowPointsResponse = try await apiClient.send(Endpoints.redeemFlowPoints(rewardId: rewardId))
        invalidateSpend()
        return response
    }

    private func invalidateSpend() {
        memory[CacheKey.flowPoints] = nil
        memory[CacheKey.shop] = nil
    }

    // MARK: - Public: Accessors derived from last-known state

    public var currentDashboard: Dashboard? { memDashboard?.value }
    public var currentStreak: StreakState? { (memory[CacheKey.streak] as? MemEntry<StreakResponse>)?.value.streak }
    public var currentProgress: [ProgressOverviewItem]? { memProgress?.value }
    public var currentBadges: [BadgeItem]? {
        (memory[CacheKey.badges] as? MemEntry<BadgesResponse>)?.value.badges.map { BadgeCatalog.named($0) }
    }

    public var flowPointsBalance: Int? { memDashboard?.value.flowPoints }
    public var tier: String? { memDashboard?.value.tier }
    public var tierProgress: Double? { memDashboard?.value.tierProgress }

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
        memProgress = nil
        memDueReviewTotal = nil
        memory = [:]
    }

    // MARK: - Disk cache helpers (run on actor executor)

    /// The one cached-read path for streak, badges, flow points, shop and tier.
    ///
    /// A fresh in-memory value is served as cached (`isFromCache`, with the time
    /// the server gave it). A network answer is stored with its time. Offline,
    /// the NEWEST of the memory and disk copies is served with its ORIGINAL
    /// time — never re-stamped — so the next call asks the network again.
    private func read<Response: Codable & Sendable>(
        _ key: String,
        ttl: TimeInterval,
        forceRefresh: Bool,
        fetch: () async throws -> Response
    ) async throws -> EngagementRead<Response> {
        let cached = memory[key] as? MemEntry<Response>
        if !forceRefresh, let cached, !cached.isStale(ttl: ttl) {
            return EngagementRead(value: cached.value, fetchedAt: cached.storedAt, isFromCache: true)
        }
        do {
            let response = try await fetch()
            let answeredAt = Date()
            memory[key] = MemEntry(value: response, storedAt: answeredAt)
            persistToDisk(key: key, encodable: response, at: answeredAt)
            return EngagementRead(value: response, fetchedAt: answeredAt, isFromCache: false)
        } catch AppError.offline {
            let disk: MemEntry<Response>? = loadEntryFromDisk(key: key)
            guard let newest = [cached, disk].compactMap({ $0 }).max(by: { $0.storedAt < $1.storedAt }) else {
                throw AppError.offline
            }
            memory[key] = newest
            return EngagementRead(value: newest.value, fetchedAt: newest.storedAt, isFromCache: true)
        }
    }

    private func persistToDisk<T: Encodable>(key: String, encodable: T, at answeredAt: Date = Date()) {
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
            existing.updatedAt = answeredAt
        } else {
            context.insert(CachedKeyValue(key: key, value: json, updatedAt: answeredAt))
        }
        do {
            try context.save()
        } catch {
            log.warning("Engagement cache write failed for key '\(key)': \(error)")
        }
    }

    /// The disk copy with the time it was written (= when the server answered).
    private func loadEntryFromDisk<T: Decodable & Sendable>(key: String) -> MemEntry<T>? {
        guard let container = modelContainer else { return nil }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first,
              let data = entry.value.data(using: .utf8),
              let value = try? JSONCoding.decoder.decode(T.self, from: data) else { return nil }
        return MemEntry(value: value, storedAt: entry.updatedAt)
    }

    // MARK: - Shared state publishing (P8.0)

    /// Builds a ``SharedAppStateSnapshot`` from a freshly-fetched ``DashboardSnapshot``
    /// and publishes it to the App Group via ``SharedStateWriter``.
    ///
    /// Every field is a value the server confirmed for THIS account, or is
    /// named in `unknownFields` (W0-ENGAGE02, invariant 5):
    /// - streak ← `/me/streak`;
    /// - goal ← this account's ``dailyGoalStore``;
    /// - today's minutes ← the Daily Goal's own answer, only while the device's
    ///   current day owns it (`DailyGoalModel.publishableTodayMinutes(in:clock:)`,
    ///   V4-05), from `DailyGoalModel.todayMinutes(in:clock:)`: a zone-bucketed body's
    ///   `todayReadingMinutes` on its `readingDayToday` (H6), else `readingDays`
    ///   for the server day ``ReadingDayClock`` calls today, or unknown;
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
        let todayMinutes = DailyGoalModel.publishableTodayMinutes(in: snapshot.dashboard, clock: readingDayClock)
        var unknown: Set<SharedAppStateUnknownField> = []
        if todayMinutes == nil { unknown.insert(.goalProgressMinutes) }
        if snapshot.dueReviewTotal == nil { unknown.insert(.dueReviewCount) }

        // V4-04 (OD-17, M18): the continue-reading card. The book is the one
        // the server says this account opened last (`lastReadAt` on
        // GET /book/me/progress, the order Home's Continue Reading rail draws),
        // described by the catalog cached in THIS account's store
        // (`library.catalog.v1`, written by LiveLibraryRepository through the
        // same container). No progress row at all is a measured "no book". An
        // order nobody measured (a row with no readable time, or a tie), or a
        // book no cached row describes, is unknown: never a guess.
        func lastOpened(_ rows: [ProgressOverviewItem]) -> ProgressOverviewItem? {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let whole = ISO8601DateFormatter()
            var stamped: [(row: ProgressOverviewItem, at: Date)] = []
            for row in rows {
                guard let raw = row.lastReadAt,
                      let at = fractional.date(from: raw) ?? whole.date(from: raw) else { return nil }
                stamped.append((row, at))
            }
            guard let latest = stamped.map(\.at).max() else { return nil }
            let newest = stamped.filter { $0.at == latest }
            return newest.count == 1 ? newest[0].row : nil
        }
        func cachedCatalogBook(_ bookId: String) -> BookCatalogItem? {
            guard let modelContainer else { return nil }
            let key = "library.catalog.v1"
            let rows = try? ModelContext(modelContainer).fetch(
                FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
            )
            guard let row = rows?.first,
                  let catalog = try? JSONCoding.decoder.decode(CatalogResponse.self, from: Data(row.value.utf8))
            else { return nil }
            let matches = catalog.books.filter { $0.bookId == bookId }
            guard matches.count == 1, let book = matches.first, !book.title.isEmpty else { return nil }
            return book
        }
        var continueRow: ProgressOverviewItem?
        var continueBook: BookCatalogItem?
        if !snapshot.progress.isEmpty {
            if let row = lastOpened(snapshot.progress), let book = cachedCatalogBook(row.bookId) {
                continueRow = row
                continueBook = book
            } else {
                unknown.insert(.continueReading)
            }
        }

        let appState = SharedAppStateSnapshot(
            streakDays: snapshot.streak.currentStreak,
            longestStreak: snapshot.streak.longestStreak,
            streakShieldsHeld: snapshot.streak.streakShieldsHeld,
            streakAtRisk: atRisk,
            continueBookId: continueBook?.bookId,
            continueBookTitle: continueBook?.title,
            continueBookCoverEmoji: continueBook?.cover?.emoji,
            continueBookCoverColor: continueBook?.cover?.color,
            continueChapterNumber: continueRow?.currentChapterNumber,
            continueProgress: continueRow?.knownCompletionFraction(totalChapterHint: continueBook?.chapterCount),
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
