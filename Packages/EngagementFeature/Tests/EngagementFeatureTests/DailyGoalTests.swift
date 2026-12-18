import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit
import Persistence

// MARK: - Helpers

private final class StubAPIClient: APIClientProtocol, Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    init(handler: @escaping Handler) { self.handler = handler }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let data = try await handler(endpoint)
        return try JSONCoding.decoder.decode(T.self, from: data)
    }
}

/// The fixed instant these tests run at: 14:00 UTC on 2026-09-26, read in UTC,
/// so the server's day and the device's day are the same day.
private let alignedClock = ReadingDayClock.fixed("2026-09-26T14:00:00Z", zone: "UTC")

/// Serves the DEPLOYED dashboard aggregate (see `DeployedEngagementBody`).
/// `readingDays` maps a server day key to its recorded milliseconds.
private func makeDashboardClient(
    readingDays: [String: Int] = [
        "2026-09-20": 600_000, "2026-09-21": 1_500_000, "2026-09-23": 900_000,
        "2026-09-24": 1_800_000, "2026-09-25": 1_200_000, "2026-09-26": 1_080_000,
    ],
    saveReadingHistory: Bool = true,
    warnings: [String] = []
) -> StubAPIClient {
    StubAPIClient { endpoint in
        switch endpoint.path {
        case "/book/me/dashboard":
            return DeployedEngagementBody.dashboard(
                readingDays: readingDays, saveReadingHistory: saveReadingHistory, warnings: warnings
            )
        case "/book/me/streak":
            return DeployedEngagementBody.streak
        default:
            throw AppError.notFound
        }
    }
}

/// A wall clock a test can move, read in an explicit zone — never the host's.
private final class ClockHand: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: Date

    init(_ iso: String) { instant = Self.date(iso) }

    func move(to iso: String) { lock.withLock { instant = Self.date(iso) } }

    func clock(zone: String) -> ReadingDayClock {
        let tz = TimeZone(identifier: zone) ?? .gmt
        return ReadingDayClock(now: { [self] in lock.withLock { instant } }, deviceTimeZone: { tz })
    }

    private static func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso) ?? Date(timeIntervalSince1970: 0)
    }
}

/// A dashboard that fails while `online` is false, the way the live client
/// reports a missing network with nothing cached.
private final class DashboardLine: @unchecked Sendable {
    private let lock = NSLock()
    private var isOnline = false
    func connect() { lock.withLock { isOnline = true } }
    var online: Bool { lock.withLock { isOnline } }
}

@MainActor
private func loadedModel(
    _ client: StubAPIClient,
    goal: Int = 30,
    clock: ReadingDayClock = alignedClock,
    store: DailyGoalStore? = nil
) async -> DailyGoalModel {
    let store = store ?? DailyGoalStore(defaults: UserDefaults(suiteName: "test.model.dailygoal.\(UUID().uuidString)"))
    store.dailyGoalMinutes = goal
    let model = DailyGoalModel(
        // The repository stamps each answer with the day it arrived on: the same clock.
        repository: EngagementRepository(apiClient: client, modelContainer: nil, readingDayClock: clock),
        store: store,
        readingDayClock: clock
    )
    model.load()
    await waitUntil { if case .loading = model.loadState { return false } else { return true } }
    return model
}

// MARK: - DailyGoalStore tests

@Suite("DailyGoalStore")
struct DailyGoalStoreTests {

    private func freshStore() -> DailyGoalStore {
        let suiteName = "test.dailygoal.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return DailyGoalStore(defaults: defaults)
    }

    @Test("defaults to 10 minutes when no value is stored")
    func defaultGoal() {
        let store = freshStore()
        #expect(store.dailyGoalMinutes == DailyGoalStore.defaultGoalMinutes)
        #expect(store.dailyGoalMinutes == 10)
    }

    @Test("persists a valid tier value")
    func persistsGoal() {
        let store = freshStore()
        store.dailyGoalMinutes = 20
        #expect(store.dailyGoalMinutes == 20)
    }

    @Test("snaps out-of-range value to nearest tier")
    func snapsToNearestTier() {
        let store = freshStore()
        store.dailyGoalMinutes = 0    // nearest tier = 10
        #expect(store.dailyGoalMinutes == 10)
        store.dailyGoalMinutes = 500  // nearest tier = 30
        #expect(store.dailyGoalMinutes == 30)
        store.dailyGoalMinutes = 15   // nearest tier = 10 or 20 (both equidistant; any valid tier)
        #expect(DailyGoalStore.tiers.contains(store.dailyGoalMinutes))
    }

    @Test("options equals the three tiers")
    func optionsCoverage() {
        #expect(DailyGoalStore.options == [10, 20, 30])
        #expect(DailyGoalStore.tiers == [10, 20, 30])
    }

    @Test("progressFraction is capped at 1.0 when over goal")
    func progressFractionCapped() {
        let store = freshStore()
        store.dailyGoalMinutes = 20
        #expect(store.progressFraction(todayMinutes: 60) == 1.0)
    }

    @Test("progressFraction returns partial when under goal")
    func progressFractionPartial() {
        let store = freshStore()
        store.dailyGoalMinutes = 20
        let fraction = store.progressFraction(todayMinutes: 10)
        #expect(abs(fraction - 0.5) < 0.001)
    }
}

// MARK: - DailyGoalState tests

@Suite("DailyGoalState")
struct DailyGoalStateTests {

    @Test("goalFraction is 0 when goalMinutes is 0")
    func zeroGoal() {
        let state = DailyGoalState(goalMinutes: 0, todayMinutes: 10, weekActivity: [])
        #expect(state.goalFraction == 0)
    }

    @Test("goalFraction clamps at 1.0 when over goal")
    func fractionClamped() {
        let state = DailyGoalState(goalMinutes: 20, todayMinutes: 40, weekActivity: [])
        #expect(state.goalFraction == 1.0)
        #expect(state.isGoalMet)
    }

    @Test("goalFraction is accurate at partial progress")
    func fractionPartial() {
        let state = DailyGoalState(goalMinutes: 30, todayMinutes: 15, weekActivity: [])
        #expect(abs(state.goalFraction - 0.5) < 0.001)
        #expect(!state.isGoalMet)
    }

    @Test("minutesRemaining is 0 when goal is met")
    func minutesRemainingZeroWhenMet() {
        let state = DailyGoalState(goalMinutes: 20, todayMinutes: 25, weekActivity: [])
        #expect(state.minutesRemaining == 0)
    }

    @Test("minutesRemaining is correct at partial progress")
    func minutesRemainingPartial() {
        let state = DailyGoalState(goalMinutes: 30, todayMinutes: 12, weekActivity: [])
        #expect(state.minutesRemaining == 18)
    }

    @Test("nudgeMessage contains 'complete' when goal is met")
    func nudgeGoalMet() {
        let state = DailyGoalState(goalMinutes: 20, todayMinutes: 25, weekActivity: [])
        #expect(state.nudgeMessage.lowercased().contains("complete"))
    }

    @Test("nudgeMessage contains 'halfway' at ~50 % progress")
    func nudgeHalfway() {
        let state = DailyGoalState(goalMinutes: 30, todayMinutes: 15, weekActivity: [])
        #expect(state.nudgeMessage.lowercased().contains("halfway") || state.nudgeMessage.contains("15"))
    }

    @Test("nudgeMessage is non-empty for zero progress")
    func nudgeZeroProgress() {
        let state = DailyGoalState(goalMinutes: 20, todayMinutes: 0, weekActivity: [])
        #expect(!state.nudgeMessage.isEmpty)
    }
}

// MARK: - DailyGoalDay tests

@Suite("DailyGoalDay")
struct DailyGoalDayTests {

    @Test("fraction is 0 when no activity")
    func fractionNoActivity() {
        let day = DailyGoalDay(date: Date(), minutesRead: 0, dailyGoal: 30)
        #expect(day.fraction == 0)
        #expect(!day.hasActivity)
    }

    @Test("fraction is capped at 1.0 when over goal")
    func fractionCapped() {
        let day = DailyGoalDay(date: Date(), minutesRead: 50, dailyGoal: 30)
        #expect(day.fraction == 1.0)
        #expect(day.isGoalMet)
    }

    @Test("dayLabel is a non-empty uppercase letter")
    func dayLabel() {
        let day = DailyGoalDay(date: Date(), minutesRead: 0, dailyGoal: 20)
        let label = day.dayLabel
        #expect(!label.isEmpty)
        #expect(label == label.uppercased())
    }

    @Test("accessibilityLabel mentions date and minutes for active day")
    func accessibilityLabelActive() {
        let day = DailyGoalDay(date: Date(), minutesRead: 15, dailyGoal: 30)
        let label = day.accessibilityLabel
        #expect(label.contains("15"))
    }

    @Test("accessibilityLabel mentions 'no reading' for inactive day")
    func accessibilityLabelInactive() {
        let day = DailyGoalDay(date: Date(), minutesRead: 0, dailyGoal: 30)
        let label = day.accessibilityLabel.lowercased()
        #expect(label.contains("no reading"))
    }
}

// MARK: - DailyGoalModel tests

@Suite("DailyGoalModel")
struct DailyGoalModelTests {

    private func freshStore(goal: Int = 30) -> DailyGoalStore {
        let suiteName = "test.model.dailygoal.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = DailyGoalStore(defaults: defaults)
        store.dailyGoalMinutes = goal
        return store
    }

    @Test("loads state from repository")
    @MainActor func loadsStateFromRepository() async throws {
        let model = await loadedModel(makeDashboardClient(readingDays: ["2026-09-26": 1_200_000]), goal: 30)

        guard case .loaded(let state) = model.loadState else {
            Issue.record("Expected .loaded but got \(model.loadState)")
            return
        }
        #expect(state.todayMinutes == 20)
        #expect(state.goalMinutes == 30)
    }

    @Test("goalFraction reflects real activity vs user goal")
    @MainActor func goalFractionAccurate() async throws {
        let model = await loadedModel(makeDashboardClient(readingDays: ["2026-09-26": 900_000]), goal: 30)

        guard case .loaded(let state) = model.loadState else { return }
        #expect(abs(state.goalFraction - 0.5) < 0.001)
    }

    @Test("setGoal persists and rebuilds state without refetch")
    @MainActor func setGoalPersistsAndRebuilds() async throws {
        let suiteName = "test.model.dailygoal.\(UUID().uuidString)"
        let store = DailyGoalStore(defaults: UserDefaults(suiteName: suiteName))
        let model = await loadedModel(makeDashboardClient(), goal: 20, store: store)

        model.setGoal(30)

        guard case .loaded(let state) = model.loadState else {
            Issue.record("Expected .loaded after setGoal")
            return
        }
        #expect(state.goalMinutes == 30)
        #expect(model.goalMinutes == 30)
        #expect(store.dailyGoalMinutes == 30)
        // Persisted, not only held: a new store over the same defaults reads it.
        #expect(DailyGoalStore(defaults: UserDefaults(suiteName: suiteName)).dailyGoalMinutes == 30)
        // Rebuilt from the answer already held: today is still the server's 18.
        #expect(state.todayMinutes == 18)
    }

    @Test("reopening the screen on a later day never shows the earlier day's minutes as today")
    @MainActor func appearOnALaterDayNeverShowsTheEarlierDayAsToday() async throws {
        struct Reopening {
            let zone: String
            let loadedAt: String
            let reopenedAt: String
            let gap: DailyGoalGap
        }
        // UTC next day, and a Toronto evening whose local date is not the server's.
        let cases = [
            Reopening(zone: "UTC", loadedAt: "2026-09-26T14:00:00Z", reopenedAt: "2026-09-27T14:00:00Z", gap: .notReported),
            Reopening(
                zone: "America/Toronto", loadedAt: "2026-09-26T14:00:00Z",
                reopenedAt: "2026-09-27T02:30:00Z", gap: .dayNotAligned
            ),
        ]
        for scenario in cases {
            let hand = ClockHand(scenario.loadedAt)
            let model = await loadedModel(
                makeDashboardClient(readingDays: ["2026-09-26": 720_000]),
                goal: 10,
                clock: hand.clock(zone: scenario.zone)
            )
            guard case .loaded(let first) = model.loadState else {
                Issue.record("Expected .loaded but got \(model.loadState)")
                continue
            }
            // The control: on the day it answered, the screen states that day.
            #expect(first.todayMinutes == 12 && first.isGoalMet)

            hand.move(to: scenario.reopenedAt)
            model.appear()
            guard case .loaded(let reopened) = model.loadState else {
                Issue.record("Expected .loaded after appear but got \(model.loadState)")
                continue
            }
            // Re-stated with the current clock the moment the screen appears.
            #expect(reopened.todayMinutes == nil, "\(scenario.zone): 09-26's 12 minutes shown as today")
            #expect(reopened.todayGap == scenario.gap)
            #expect(!reopened.isGoalMet)
            #expect(reopened.weekActivity.last?.dayKey == "2026-09-27")
            #expect(reopened.weekActivity.last?.minutesRead == nil)
            #expect(reopened.weekActivity.allSatisfy { !$0.isToday || $0.dayKey == "2026-09-27" })
        }
    }

    @Test("Try Again after a failed first load reaches the server's answer")
    @MainActor func tryAgainAfterAFailedFirstLoadLoads() async throws {
        let line = DashboardLine()
        let client = StubAPIClient { endpoint in
            guard line.online else { throw AppError.offline }
            guard endpoint.path == "/book/me/dashboard" else { throw AppError.notFound }
            return DeployedEngagementBody.dashboard(readingDays: ["2026-09-26": 720_000])
        }
        let model = await loadedModel(client, goal: 10)
        guard case .error = model.loadState else {
            Issue.record("Expected .error for an offline first load, got \(model.loadState)")
            return
        }

        line.connect()
        // What the error view's "Try Again" button calls.
        model.load()
        await waitUntil { if case .loaded = model.loadState { return true } else { return false } }

        guard case .loaded(let state) = model.loadState else {
            Issue.record("Try Again left the screen at \(model.loadState)")
            return
        }
        #expect(state.todayMinutes == 12)
    }

    @Test("an unknown day's bar is drawn unlike a day with no reading")
    func unknownDayIsNotDrawnAsAnEmptyDay() {
        let unknown = DailyGoalDay(date: .distantPast, minutesRead: nil, dailyGoal: 10)
        let empty = DailyGoalDay(date: .distantPast, minutesRead: 0, dailyGoal: 10)
        #expect(unknown.barStyle == .unknown)
        #expect(empty.barStyle == .empty)
        #expect(DailyGoalDay(date: .distantPast, minutesRead: 4, dailyGoal: 10).barStyle == .partial)
        #expect(DailyGoalDay(date: .distantPast, minutesRead: 10, dailyGoal: 10).barStyle == .goalMet)
    }

    @Test("weekActivity contains exactly 7 server days ordered oldest-first")
    @MainActor func weekActivityCount() async throws {
        let model = await loadedModel(makeDashboardClient(), goal: 20)

        guard case .loaded(let state) = model.loadState else { return }
        #expect(state.weekActivity.count == 7)
        #expect(state.weekActivity.map(\.dayKey) == [
            "2026-09-20", "2026-09-21", "2026-09-22", "2026-09-23", "2026-09-24", "2026-09-25", "2026-09-26",
        ])

        // Last entry is today: the server's day AND the device's.
        #expect(state.weekActivity.last?.isToday == true)
        #expect(state.weekActivity.dropLast().allSatisfy { !$0.isToday })

        // Dates must be monotonically increasing
        let dates = state.weekActivity.map { $0.date }
        let ascending = zip(dates, dates.dropFirst()).allSatisfy { $0 < $1 }
        #expect(ascending)
    }

    @Test("weekActivity activity values come from readingDays")
    @MainActor func weekActivityValues() async throws {
        let model = await loadedModel(makeDashboardClient(), goal: 20)

        guard case .loaded(let state) = model.loadState else { return }
        #expect(state.weekActivity.map(\.minutesRead) == [10, 25, 0, 15, 30, 20, 18])
        #expect(state.todayMinutes == 18)
        // A day the server recorded nothing on is a known zero.
        #expect(state.weekActivity[2].accessibilityLabel.lowercased().contains("no reading"))
    }

    @Test("deployed aggregate: today's minutes come from readingDays")
    @MainActor func deployedAggregateTodayMinutesComeFromReadingDays() async throws {
        let model = await loadedModel(makeDashboardClient(readingDays: ["2026-09-26": 720_000]), goal: 10)

        guard case .loaded(let state) = model.loadState else {
            Issue.record("Expected .loaded but got \(model.loadState)")
            return
        }
        // 720000 ms → 12 whole minutes; not the adapter's todayReadingMinutes (0).
        #expect(state.todayMinutes == 12)
        #expect(state.todayGap == nil)
        #expect(state.weekActivity.last?.minutesRead == 12)
        #expect(state.isGoalMet)
    }

    @Test("history opted out, or a readingDays warning, renders unknown — never zero")
    @MainActor func readingHistoryOptOutAndReadingDaysWarningRenderUnknown() async throws {
        let optedOut = await loadedModel(makeDashboardClient(saveReadingHistory: false))
        let failed = await loadedModel(makeDashboardClient(warnings: ["readingDays"]))

        for (model, gap) in [(optedOut, DailyGoalGap.historyOff), (failed, .notReported)] {
            guard case .loaded(let state) = model.loadState else {
                Issue.record("Expected .loaded but got \(model.loadState)")
                continue
            }
            #expect(state.todayMinutes == nil)
            #expect(state.todayGap == gap)
            #expect(state.weekGap == gap)
            #expect(state.goalFraction == 0 && !state.isGoalMet)
            #expect(state.weekActivity.allSatisfy { $0.minutesRead == nil })
            // No day claims "no reading", and the nudge claims no empty day.
            #expect(state.weekActivity.allSatisfy { !$0.accessibilityLabel.lowercased().contains("no reading") })
            #expect(state.nudgeMessage == DailyGoalState.unknownMessage(gap))
        }
    }

    @Test("week bars use the server's UTC day keys, and today is unknown when the days differ")
    @MainActor func weekBarsUseServerDayKeysInUTC() async throws {
        // 22:30 on 2026-09-26 in Toronto is 02:30Z on 2026-09-27.
        let evening = ReadingDayClock.fixed("2026-09-27T02:30:00Z", zone: "America/Toronto")
        let model = await loadedModel(
            makeDashboardClient(readingDays: ["2026-09-26": 600_000, "2026-09-27": 720_000]),
            clock: evening
        )

        guard case .loaded(let state) = model.loadState else {
            Issue.record("Expected .loaded but got \(model.loadState)")
            return
        }
        // The row keyed 2026-09-27 is kept, as the 09-27 bar...
        #expect(state.weekActivity.last?.dayKey == "2026-09-27")
        #expect(state.weekActivity.last?.minutesRead == 12)
        #expect(state.weekActivity.dropLast().last?.dayKey == "2026-09-26")
        #expect(state.weekActivity.dropLast().last?.minutesRead == 10)
        // ...labelled with the day it covers, in UTC.
        #expect(state.weekActivity.last?.accessibilityLabel.contains("27") == true)
        // ...and never shown as the reader's local today (the 26th).
        #expect(state.todayMinutes == nil)
        #expect(state.todayGap == .dayNotAligned)
        #expect(state.weekActivity.allSatisfy { !$0.isToday })
        #expect(state.daysAreUTC)
    }

    @Test("a body with no readingDays at all is unknown")
    @MainActor func canonicalShapeIsUnknown() async throws {
        let canonical = StubAPIClient { endpoint in
            guard endpoint.path == "/book/me/dashboard" else { throw AppError.notFound }
            return try JSONCoding.encoder.encode(DashboardResponse(dashboard: .fixture))
        }
        let model = await loadedModel(canonical)

        guard case .loaded(let state) = model.loadState else { return }
        // `Dashboard.fixture.todayReadingMinutes` is 20: never read.
        #expect(state.todayMinutes == nil)
        #expect(state.weekGap == .notReported)
    }

    @Test("currentState returns nil before load")
    @MainActor func currentStateBeforeLoad() {
        let repo = EngagementRepository(apiClient: makeDashboardClient(), modelContainer: nil)
        let model = DailyGoalModel(repository: repo)
        #expect(model.currentState == nil)
    }

    @Test("currentState returns state after load")
    @MainActor func currentStateAfterLoad() async throws {
        let model = await loadedModel(makeDashboardClient(), goal: 30)

        #expect(model.currentState != nil)
        #expect(model.currentState?.goalMinutes == 30)
    }

    @Test("goalMinutes reflects store value")
    @MainActor func goalMinutesReflectsStore() {
        let repo = EngagementRepository(apiClient: makeDashboardClient(), modelContainer: nil)
        let store = freshStore(goal: 30)
        let model = DailyGoalModel(repository: repo, store: store)
        #expect(model.goalMinutes == 30)
    }
}

// MARK: - The reader's own day (H6, OD-29, invariant 47)

/// W2-BE-READING-DAY's `dashboard.get` fixture, from the owning branch (backend `f6c776d`,
/// `_contracts/native-contract-registry.ts:3400-3420, :3770-3792`): a Toronto reader at
/// 22:30 on 2026-09-26 (02:30Z on 09-27); a legacy UTC row and a zoned row. Abbreviated:
/// keys the client does not read are dropped.
private func zoneBucketedClient(zone: String = "America/Toronto", today: String = "2026-09-26", minutes: String = "12") -> StubAPIClient {
    let body = Data(("""
    {"settings":{"privacy":{"saveReadingHistory":true}},"progress":[],"readingDays":[{"userId":"user-synthetic",    "dayKey":"2026-09-25","totalActiveMs":540000},{"userId":"user-synthetic","dayKey":"2026-09-26","totalActiveMs":720000,    "timezone":"America/Toronto"}],"insightPointsBalance":140,"readingDayTimezone":"\(zone)","readingDayToday":"\(today)",
    """ + #""todayReadingMinutes":\#(minutes),"partial":false,"warnings":[]}"#).utf8)
    return StubAPIClient { endpoint in
        if endpoint.isReviewStats { return DeployedEngagementBody.reviewStats(dueCards: 0) }
        switch endpoint.path {
        case "/book/me/dashboard": return body
        case "/book/me/streak": return DeployedEngagementBody.streak
        case "/book/me/progress": return DeployedEngagementBody.emptyProgress
        default: throw AppError.notFound
        }
    }
}

@Suite("DailyGoal on the reader's own day (H6)")
@MainActor struct DailyGoalReaderDayTests {
    /// 22:30 on 2026-09-26 in Toronto = 02:30Z on 2026-09-27.
    static let torontoEvening = ReadingDayClock.fixed("2026-09-27T02:30:00Z", zone: "America/Toronto")

    @Test("a zone-bucketed body anchors today and the week on readingDayToday, not the UTC date")
    func zoneBucketedBodyAnchorsTodayAndWeekOnReadingDayToday() async throws {
        let model = await loadedModel(zoneBucketedClient(), clock: Self.torontoEvening)
        let state = try #require(model.currentState, "not loaded: \(model.loadState)")
        #expect(state.todayMinutes == 12 && state.todayGap == nil && !state.daysAreUTC)
        #expect(state.weekActivity.map(\.dayKey) == (20...26).map { "2026-09-\($0)" })
        #expect(state.weekActivity.map(\.isToday) == Array(repeating: false, count: 6) + [true])
        #expect(state.weekActivity.last?.minutesRead == 12 && state.weekActivity.last?.accessibilityLabel.contains("26") == true)
        #expect(state.weekActivity.dropLast().last?.minutesRead == 9)
    }

    @Test("the server's zone is a zone, never compared with the one sent; null minutes and a passed day are unknown")
    func aliasNullAndPassedDay() async throws {
        // 02:30Z on 09-27 is 08:00 on 09-27 in India: sent Asia/Kolkata, reported Asia/Calcutta.
        let india = ReadingDayClock.fixed("2026-09-27T02:30:00Z", zone: "Asia/Kolkata")
        let alias = await loadedModel(zoneBucketedClient(zone: "Asia/Calcutta", today: "2026-09-27", minutes: "4"), clock: india)
        #expect(alias.currentState?.todayMinutes == 4 && alias.currentState?.weekActivity.last?.isToday == true)
        let null = await loadedModel(zoneBucketedClient(minutes: "null"), clock: Self.torontoEvening)
        #expect(null.currentState?.todayMinutes == nil && null.currentState?.todayGap == .notReported)
        #expect(null.currentState?.weekActivity.last?.minutesRead == nil)
        let passed = await loadedModel(zoneBucketedClient(), clock: ReadingDayClock.fixed("2026-09-28T02:30:00Z", zone: "America/Toronto"))
        #expect(passed.currentState?.todayMinutes == nil && passed.currentState?.weekActivity.contains(where: \.isToday) == false)
    }

    @Test("the App Group publish states the reader-day minutes the screen shows")
    func publishUsesTheReaderDay() async throws {
        let store = DailyGoalStore(defaults: UserDefaults(suiteName: "cf-reader-day-\(UUID().uuidString)"), keyPrefix: "a.")
        let recorder = ReaderDayPublishRecorder()
        _ = try await EngagementRepository(
            apiClient: zoneBucketedClient(), modelContainer: nil, dailyGoalStore: store,
            sharedState: recorder, readingDayClock: Self.torontoEvening
        ).fetchDashboardSnapshot()
        #expect(await recorder.published.last?.confirmedGoalProgressMinutes == 12)
    }
}

private actor ReaderDayPublishRecorder: SharedAppStatePublishing {
    private(set) var published: [SharedAppStateSnapshot] = []
    func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async { published.append(snapshot) }
    func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async { published.append(snapshot) }
    func updateGoalState(goalMinutes: Int, progressMinutes: Int?, seal: (any SharedStateWriteSeal)?) async {}
}
