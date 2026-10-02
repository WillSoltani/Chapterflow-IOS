import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// MARK: - Test helpers

private final class StubAPIClient: APIClientProtocol, Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    init(handler: @escaping Handler) { self.handler = handler }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let data = try await handler(endpoint)
        return try JSONCoding.decoder.decode(T.self, from: data)
    }
}

private func makeStreakRepository(streak: StreakState) -> EngagementRepository {
    let client = StubAPIClient { endpoint in
        switch endpoint.path {
        case "/book/me/streak":
            return try JSONCoding.encoder.encode(StreakResponse(streak: streak))
        default:
            throw AppError.notFound
        }
    }
    return EngagementRepository(apiClient: client, modelContainer: nil)
}

/// Builds a StreakState where `lastActivityDate` is today.
private func streakWithActivityToday(currentStreak: Int = 5) -> StreakState {
    let today = StreakModel.iso8601String(from: Calendar.current.startOfDay(for: Date()))
    return StreakState(
        currentStreak: currentStreak,
        longestStreak: 21,
        streakShieldsHeld: 2,
        lastActivityDate: today,
        streakHistory: nil,
        consistencyLast30: nil,
        milestonesReached: nil
    )
}

/// Builds a StreakState where `lastActivityDate` is yesterday.
private func streakWithActivityYesterday(currentStreak: Int = 3) -> StreakState {
    let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
    let dateStr = StreakModel.iso8601String(from: yesterday)
    return StreakState(
        currentStreak: currentStreak,
        longestStreak: 10,
        streakShieldsHeld: 1,
        lastActivityDate: dateStr,
        streakHistory: nil,
        consistencyLast30: nil,
        milestonesReached: nil
    )
}

// MARK: - HeatmapDay tests

// CL-110: a cell is keyed by the server's day string and says whether the
// server covered it. These replace the `HeatmapDay(date:minutesRead:)` tests,
// whose zero-minute default was the fiction a missing day was drawn with.
@Suite("HeatmapDay")
struct HeatmapDayTests {

    @Test("hasActivity is false when minutesRead is zero")
    func noActivity() {
        let day = HeatmapDay(dayKey: "2026-09-27", minutesRead: 0)
        #expect(!day.hasActivity)
        #expect(day.isCovered)
        #expect(day.intensity == 0)
    }

    @Test("hasActivity is true when minutesRead is positive")
    func withActivity() {
        let day = HeatmapDay(dayKey: "2026-09-27", minutesRead: 30)
        #expect(day.hasActivity)
        #expect(day.intensity > 0)
    }

    @Test("intensity clamps at 1.0 for 60+ minutes")
    func intensityClamped() {
        let day = HeatmapDay(dayKey: "2026-09-27", minutesRead: 120)
        #expect(day.intensity == 1.0)
    }

    @Test("intensity is proportional below cap")
    func intensityProportional() {
        let day = HeatmapDay(dayKey: "2026-09-27", minutesRead: 30)
        #expect(abs(day.intensity - 0.5) < 0.001)
    }

    @Test("accessibilityLabel describes a recorded zero-minute day")
    func zeroLabel() {
        let day = HeatmapDay(dayKey: "2026-09-27", minutesRead: 0)
        #expect(day.accessibilityLabel.contains("no reading recorded"))
    }

    @Test("accessibilityLabel describes active day")
    func activeLabel() {
        let day = HeatmapDay(dayKey: "2026-09-27", minutesRead: 15)
        #expect(day.accessibilityLabel.contains("15"))
    }

    @Test("the label names the server's calendar date, whatever the device zone")
    func labelNamesTheServerDate() {
        let day = HeatmapDay(dayKey: "2026-09-27", minutesRead: 15, timeZoneIdentifier: "UTC")
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        // 2026-09-27T12:00Z is the 27th in every zone from UTC-11 to UTC+11.
        let expected = Date(timeIntervalSince1970: 1_790_510_400).formatted(style)
        #expect(day.dateLabel == expected)
        #expect(HeatmapDay(dayKey: "2026-02-30", minutesRead: 1).dateLabel == "2026-02-30")
    }
}

// MARK: - StreakModel.isAtRisk tests

@Suite("StreakModel isAtRisk")
@MainActor
struct StreakModelAtRiskTests {

    @Test("not at risk when streak is zero")
    func zeroStreak() async {
        let streak = StreakState(
            currentStreak: 0, longestStreak: 0, streakShieldsHeld: 0,
            lastActivityDate: nil, streakHistory: nil
        )
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        _ = try? await repo.fetchStreak()
        // Load state manually
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(!sut.isAtRisk)
    }

    @Test("not at risk when activity landed today")
    func activityToday() async throws {
        let streak = streakWithActivityToday()
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        // Activity today → never at risk regardless of hour
        #expect(!sut.isAtRisk)
    }
}

// MARK: - StreakModel milestone derivation tests

@Suite("StreakModel milestone derivation")
@MainActor
struct StreakModelMilestoneTests {

    @Test("reachedMilestones uses server list when available")
    func serverMilestones() async throws {
        let streak = StreakState(
            currentStreak: 14, longestStreak: 30, streakShieldsHeld: 2,
            lastActivityDate: nil, streakHistory: nil,
            consistencyLast30: nil, milestonesReached: [7, 14]
        )
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(sut.reachedMilestones == [7, 14])
    }

    @Test("reachedMilestones derives from currentStreak when server list is nil")
    func derivedMilestones() async throws {
        let streak = StreakState(
            currentStreak: 30, longestStreak: 30, streakShieldsHeld: 0,
            lastActivityDate: nil, streakHistory: nil,
            consistencyLast30: nil, milestonesReached: nil
        )
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(sut.reachedMilestones == [7, 14, 30])
    }

    @Test("nextMilestone returns the smallest uncrossed threshold")
    func nextMilestone() async throws {
        let streak = StreakState(
            currentStreak: 15, longestStreak: 20, streakShieldsHeld: 0,
            lastActivityDate: nil, streakHistory: nil,
            consistencyLast30: nil, milestonesReached: [7, 14]
        )
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(sut.nextMilestone == 30)
    }

    @Test("nextMilestone is nil when all milestones passed")
    func allMilestonesDone() async throws {
        let streak = StreakState(
            currentStreak: 400, longestStreak: 400, streakShieldsHeld: 0,
            lastActivityDate: nil, streakHistory: nil,
            consistencyLast30: nil, milestonesReached: [7, 14, 30, 60, 100, 365]
        )
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(sut.nextMilestone == nil)
    }

    @Test("nextMilestoneProgress is 0 at start of interval")
    func progressAtStart() async throws {
        let streak = StreakState(
            currentStreak: 7, longestStreak: 7, streakShieldsHeld: 0,
            lastActivityDate: nil, streakHistory: nil,
            consistencyLast30: nil, milestonesReached: [7]
        )
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        // Next milestone is 14; current is 7; previous is 7 → progress = (7-7)/(14-7) = 0
        #expect(abs(sut.nextMilestoneProgress - 0.0) < 0.001)
    }
}

// MARK: - StreakModel heatmap tests (CL-110)

/// A repository whose `/book/me/streak` answers with `json` verbatim, so a test
/// decodes exactly the body a route sends (absent vs `null` vs array included).
private func makeRawStreakRepository(json: String) -> EngagementRepository {
    let client = StubAPIClient { endpoint in
        guard endpoint.path == "/book/me/streak" else { throw AppError.notFound }
        return Data(json.utf8)
    }
    return EngagementRepository(apiClient: client, modelContainer: nil)
}

/// The W1-BE-PROFILE-PREFS extended `GET /book/me/streak` body
/// (`me/streak/route.ts:52-68` @ backend e2326db; keys and order as the
/// W1-BE-PROFILE-PREFS brief's fixture), with the window the route builds
/// (`streak-history-core.ts` `consistencyWindowDayKeys`): 30 consecutive dates,
/// oldest first, ending at `today` in `consistencyTimezone`.
private func w1StreakBody(
    today: String = "2026-09-27",
    zone: String = "UTC",
    minutes: [String: Int] = [:],
    omitting: Set<String> = []
) -> String {
    let keys = HeatmapDay.window(endingAt: today, count: 30).filter { !omitting.contains($0) }
    let days = keys.map { #"{"date":"\#($0)","minutesRead":\#(minutes[$0] ?? 0)}"# }
    return #"""
    {"currentStreak":3,"longestStreak":9,"lastActiveDate":"2026-09-26","shieldsHeld":1,"consistencyScore":40,
     "consistencyLast30":[\#(days.joined(separator: ","))],
     "consistencyTimezone":"\#(zone)","nextMilestone":{"days":7,"ip":50,"daysRemaining":4},"milestonesReached":[3]}
    """#
}

/// 2026-09-26 22:30 in America/Toronto (EDT, UTC-4) = 2026-09-27 02:30Z: the
/// reader's device says the 26th while the server's UTC day is the 27th.
private let torontoLateEvening = Date(timeIntervalSince1970: 1_790_476_200)

@MainActor
private func loadedStreakModel(json: String) async -> StreakModel {
    let sut = StreakModel(
        repository: makeRawStreakRepository(json: json),
        celebrationPresenter: CelebrationPresenter(),
        userDefaults: UserDefaults(suiteName: "StreakHeatmap.\(UUID().uuidString)") ?? .standard
    )
    sut.now = { torontoLateEvening }
    sut.load()
    await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
    return sut
}

// Replaces `alwaysThirtyDays`, `prefersConsistencyLast30` and
// `paddedMissingDays` DELIBERATELY: they pinned the fiction this package fixes
// (30 device-calendar cells whatever the server sent, a missing day drawn as a
// zero-minute day, and the never-deployed `streakHistory` as a fallback).
@Suite("StreakModel heatmap")
@MainActor
struct StreakModelHeatmapTests {

    @Test("the heatmap is hidden when the body carries no history: absent (deployed) or null (history off)")
    func heatmapHiddenWhenHistoryIsNullOrAbsent() async throws {
        // Deployed `me/streak/route.ts:29-43` @ ef6f6a7ee: no day array at all.
        let deployed = #"""
        {"currentStreak":3,"longestStreak":9,"lastActiveDate":"2026-09-26","shieldsHeld":1,"consistencyScore":40,
         "nextMilestone":{"days":7,"ip":50,"daysRemaining":4},"milestonesReached":[3]}
        """#
        // W1 route with `settings.privacy.saveReadingHistory === false`:
        // `consistencyLast30: null` (`streak-history-core.ts` honesty rules).
        let historyOff = #"""
        {"currentStreak":3,"longestStreak":9,"lastActiveDate":"2026-09-26","shieldsHeld":1,"consistencyScore":40,
         "consistencyLast30":null,"consistencyTimezone":"UTC",
         "nextMilestone":{"days":7,"ip":50,"daysRemaining":4},"milestonesReached":[3]}
        """#
        for body in [deployed, historyOff] {
            let sut = await loadedStreakModel(json: body)
            guard case .loaded = sut.loadState else {
                Issue.record("the streak did not load: \(sut.loadState)")
                continue
            }
            #expect(sut.heatmapDays.isEmpty, "fabricated \(sut.heatmapDays.count) cells from a body with no history")
            #expect(sut.heatmapTimeZoneNote(deviceTimeZone: TimeZone(identifier: "America/Toronto") ?? .gmt) == nil)
        }
    }

    @Test("cells are the server's date keys, never re-keyed to the device calendar")
    func heatmapCellsUseServerDateKeysNotDeviceCalendar() async throws {
        let sut = await loadedStreakModel(
            json: w1StreakBody(today: "2026-09-27", minutes: ["2026-09-27": 12, "2026-09-20": 25])
        )
        let days = sut.heatmapDays
        try #require(days.count == 30)
        #expect(days.first?.dayKey == "2026-08-29")
        // The server's newest day is the 27th (UTC) although the device's local
        // date is the 26th; it is the LAST cell, with its own minutes.
        #expect(days.last?.dayKey == "2026-09-27")
        #expect(days.last?.minutesRead == 12)
        #expect(days[28].dayKey == "2026-09-26")
        #expect(days[28].minutesRead == 0)
        #expect(days.first { $0.dayKey == "2026-09-20" }?.minutesRead == 25)
        #expect(days.allSatisfy { $0.isCovered })
        #expect(days.allSatisfy { $0.timeZoneIdentifier == "UTC" })
        // Server order: oldest first, unique, consecutive.
        #expect(days.map(\.dayKey) == HeatmapDay.window(endingAt: "2026-09-27", count: 30))
    }

    @Test("a non-UTC consistencyTimezone is kept as the value the server sent")
    func heatmapKeepsNonUTCConsistencyTimezoneAsAValue() async throws {
        let body = w1StreakBody(today: "2026-09-26", zone: "America/Toronto", minutes: ["2026-09-26": 7])
        let decoded = try JSONCoding.decoder.decode(StreakResponse.self, from: Data(body.utf8))
        #expect(decoded.streak.consistencyTimezone == "America/Toronto")

        let sut = await loadedStreakModel(json: body)
        let days = sut.heatmapDays
        try #require(days.count == 30)
        #expect(days.allSatisfy { $0.timeZoneIdentifier == "America/Toronto" })
        #expect(days.last?.dayKey == "2026-09-26")
        #expect(days.last?.minutesRead == 7)
        // Rendered: a reader in another zone is told whose days these are.
        let note = sut.heatmapTimeZoneNote(deviceTimeZone: TimeZone(identifier: "UTC") ?? .gmt)
        #expect(note?.contains("America/Toronto") == true)
        #expect(sut.heatmapTimeZoneNote(deviceTimeZone: TimeZone(identifier: "America/Toronto") ?? .gmt) == nil)

        // An alias the device would not use itself stays exactly as sent.
        let alias = await loadedStreakModel(json: w1StreakBody(today: "2026-09-27", zone: "Asia/Calcutta"))
        #expect(alias.heatmapDays.allSatisfy { $0.timeZoneIdentifier == "Asia/Calcutta" })
        #expect(alias.heatmapTimeZoneNote(deviceTimeZone: TimeZone(identifier: "Asia/Kolkata") ?? .gmt)?
            .contains("Asia/Calcutta") == true)
    }

    @Test("a day the array does not cover is 'no data', distinct from a recorded zero")
    func uncoveredDayIsNoDataNotNoReading() async throws {
        let sut = await loadedStreakModel(
            json: w1StreakBody(today: "2026-09-27", minutes: ["2026-09-27": 12], omitting: ["2026-09-10"])
        )
        let days = sut.heatmapDays
        try #require(days.count == 30)
        let uncovered = try #require(days.first { $0.dayKey == "2026-09-10" })
        #expect(uncovered.minutesRead == nil)
        #expect(!uncovered.isCovered)
        #expect(uncovered.accessibilityLabel.contains("no data"))
        #expect(!uncovered.accessibilityLabel.contains("no reading"))

        let recordedZero = try #require(days.first { $0.dayKey == "2026-09-11" })
        #expect(recordedZero.minutesRead == 0)
        #expect(recordedZero.accessibilityLabel.contains("no reading recorded"))
        #expect(days.filter { !$0.isCovered }.count == 1)
    }
}

// MARK: - Once-per-day celebration guard tests

/// Provides an isolated UserDefaults suite so parallel tests do not share state.
private func isolatedDefaults() -> UserDefaults {
    // Use a UUID-based suite name to guarantee each call gets a fresh store.
    let suite = "com.chapterflow.test.\(UUID().uuidString)"
    // swiftlint:disable:next force_unwrapping
    return UserDefaults(suiteName: suite)!
}

@Suite("StreakModel once-per-day celebration guard")
@MainActor
struct StreakModelCelebrationGuardTests {

    @Test("milestone celebration fires on first load when activity is today")
    func firesOnFirstLoad() async throws {
        let defaults = isolatedDefaults()
        let presenter = CelebrationPresenter()
        // 7 is a real streak milestone — a milestone day celebrates on first load.
        let streak = streakWithActivityToday(currentStreak: 7)
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: presenter, userDefaults: defaults)
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(presenter.isPresenting, "A milestone day should celebrate on first load")
    }

    @Test("celebration does not fire on second load the same calendar day")
    func doesNotFireTwice() async throws {
        let defaults = isolatedDefaults()
        let presenter = CelebrationPresenter()
        let streak = streakWithActivityToday(currentStreak: 7)
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: presenter, userDefaults: defaults)

        // First load
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        presenter.dismissAll()

        // Second load (refresh)
        await sut.refresh()
        #expect(!presenter.isPresenting, "Second load must not re-fire the celebration")
    }

    @Test("no celebration when streak is zero")
    func noFireWhenZeroStreak() async throws {
        let defaults = isolatedDefaults()
        let presenter = CelebrationPresenter()
        let streak = StreakState(
            currentStreak: 0, longestStreak: 5, streakShieldsHeld: 0,
            lastActivityDate: nil, streakHistory: nil
        )
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: presenter, userDefaults: defaults)
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(!presenter.isPresenting)
    }

    @Test("no celebration when lastActivityDate is yesterday")
    func noFireWhenYesterdayActivity() async throws {
        let defaults = isolatedDefaults()
        let presenter = CelebrationPresenter()
        let streak = streakWithActivityYesterday()
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: presenter, userDefaults: defaults)
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(!presenter.isPresenting)
    }

    @Test("milestone event fires instead of increment on milestone day")
    func milestoneEventOnMilestoneDay() async throws {
        let defaults = isolatedDefaults()
        let presenter = CelebrationPresenter()
        let streak = streakWithActivityToday(currentStreak: 7) // 7 = first milestone
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: presenter, userDefaults: defaults)
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(presenter.currentEvent == .streakMilestone(streak: 7))
    }

    // Anti-inflation (WP-ENGAGE-01, DESIGN_LANGUAGE_SPEC §Motion): a plain daily
    // streak increment is NOT a real milestone (only streak multiples are), so it
    // must not inflate into a full-screen celebration.
    @Test("no celebration on a non-milestone streak-increment day")
    func noCelebrationOnNormalDay() async throws {
        let defaults = isolatedDefaults()
        let presenter = CelebrationPresenter()
        let streak = streakWithActivityToday(currentStreak: 5) // 5 is not a milestone
        let repo = makeStreakRepository(streak: streak)
        let sut = StreakModel(repository: repo, celebrationPresenter: presenter, userDefaults: defaults)
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        #expect(sut.loadState.isLoaded, "State still loads normally")
        #expect(presenter.currentEvent == nil)
        #expect(!presenter.isPresenting)
    }
}

private extension StreakModel.LoadState {
    var isLoaded: Bool { if case .loaded = self { return true } else { return false } }
}

// MARK: - StreakState model decoding tests

@Suite("StreakState tolerant decoding")
struct StreakStateDecodingTests {

    @Test("decodes consistencyLast30 and milestonesReached when present")
    func decodesNewFields() throws {
        let json = """
        {
            "streak": {
                "currentStreak": 14,
                "longestStreak": 30,
                "streakShieldsHeld": 2,
                "lastActivityDate": "2026-07-02",
                "consistencyLast30": [
                    {"date": "2026-07-01", "minutesRead": 20},
                    {"date": "2026-07-02", "minutesRead": 35}
                ],
                "milestonesReached": [7, 14]
            }
        }
        """.data(using: .utf8)!

        let resp = try JSONCoding.decoder.decode(StreakResponse.self, from: json)
        #expect(resp.streak.consistencyLast30?.count == 2)
        #expect(resp.streak.milestonesReached == [7, 14])
        #expect(resp.streak.currentStreak == 14)
    }

    @Test("decodes without new fields (backward compatible)")
    func decodesWithoutNewFields() throws {
        let json = """
        {
            "streak": {
                "currentStreak": 3,
                "longestStreak": 8,
                "streakShieldsHeld": 0,
                "lastActivityDate": null
            }
        }
        """.data(using: .utf8)!

        let resp = try JSONCoding.decoder.decode(StreakResponse.self, from: json)
        #expect(resp.streak.consistencyLast30 == nil)
        #expect(resp.streak.milestonesReached == nil)
        #expect(resp.streak.currentStreak == 3)
    }

    @Test("decodes with unknown future fields without crashing")
    func toleratesUnknownFields() throws {
        let json = """
        {
            "streak": {
                "currentStreak": 5,
                "longestStreak": 10,
                "streakShieldsHeld": 1,
                "lastActivityDate": "2026-07-02",
                "newFieldFromFuture": "should be ignored",
                "anotherNewField": 42
            }
        }
        """.data(using: .utf8)!

        let resp = try JSONCoding.decoder.decode(StreakResponse.self, from: json)
        #expect(resp.streak.currentStreak == 5)
    }
}

// MARK: - Try Again from the error state

/// A streak route that fails while offline, the way the live client reports a
/// missing network with nothing cached.
private final class StreakLine: @unchecked Sendable {
    private let lock = NSLock()
    private var isOnline = false
    func connect() { lock.withLock { isOnline = true } }
    var online: Bool { lock.withLock { isOnline } }
}

@Suite("StreakModel Try Again")
@MainActor
struct StreakModelRetryTests {

    @Test("Try Again after a failed first load reaches the server's streak")
    func tryAgainAfterAFailedFirstLoadLoads() async throws {
        let line = StreakLine()
        let streak = streakWithActivityYesterday(currentStreak: 3)
        let client = StubAPIClient { endpoint in
            guard line.online else { throw AppError.offline }
            guard endpoint.path == "/book/me/streak" else { throw AppError.notFound }
            return try JSONCoding.encoder.encode(StreakResponse(streak: streak))
        }
        let sut = StreakModel(
            repository: EngagementRepository(apiClient: client, modelContainer: nil),
            celebrationPresenter: CelebrationPresenter(),
            userDefaults: isolatedDefaults()
        )
        sut.load()
        await waitUntil { if case .error = sut.loadState { return true } else { return false } }
        guard case .error = sut.loadState else {
            Issue.record("Expected .error for an offline first load, got \(sut.loadState)")
            return
        }

        line.connect()
        // What the error view's "Try Again" button calls.
        sut.load()
        await waitUntil { if case .loaded = sut.loadState { return true } else { return false } }

        guard case .loaded(let loaded) = sut.loadState else {
            Issue.record("Try Again left the screen at \(sut.loadState)")
            return
        }
        #expect(loaded.currentStreak == 3)
    }
}
