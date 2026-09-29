import Testing
import Foundation
import SwiftData
@testable import EngagementFeature
import CoreKit
import Models
import Networking
import Persistence

/// W0-ENGAGE02 gate, round 1 — a cached answer is the server's word only about
/// the days it covered (invariants 2 and 5: unknown is not zero).
///
/// RED PROOF (`bb985c5`): offline on the day after the cache was written, the
/// disk-cached dashboard came back as `.recorded(rows as of that day)`, so
/// today — a day with no row — read as a recorded 0. The Daily Goal said
/// "0 of N" with the start-your-habit nudge, and the App Group snapshot stated
/// `goalProgressMinutes = 0` as confirmed, although the server never reported
/// on that day at all.
@Suite("Engagement stale cache")
struct EngagementStaleCacheTests {

    @MainActor
    @Test("an offline answer from an earlier day's cache says nothing about today")
    func offlineCacheFromAnEarlierDayLeavesTodayUnknown() async throws {
        // Through the funnel: an unguarded open races the guarded ones in this
        // test binary (`ModelStoreOpenerTests` scans every package's tests).
        let schema = Schema([CachedKeyValue.self])
        let container = try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let store = DailyGoalStore(
            defaults: UserDefaults(suiteName: "cf-stale-cache-\(UUID().uuidString)"),
            keyPrefix: "account.stale."
        )
        store.dailyGoalMinutes = 10
        let recorder = StaleCacheRecorder()
        // 14:00 UTC, read in UTC: the server's day is the reader's day.
        let answeredDay = ReadingDayClock.fixed("2026-09-26T14:00:00Z", zone: "UTC")
        let nextDay = ReadingDayClock.fixed("2026-09-27T14:00:00Z", zone: "UTC")

        // Online on the 26th: the server records 12 minutes for the 26th, and
        // the answer lands in the disk cache.
        let online = EngagementRepository(
            apiClient: StaleCacheClient(online: true), modelContainer: container,
            dailyGoalStore: store, sharedState: recorder, readingDayClock: answeredDay
        )
        _ = try await online.fetchDashboardSnapshot()
        // The control: on the day it answered, the cache states that day.
        #expect(await recorder.published.last?.confirmedGoalProgressMinutes == 12)

        // Offline on the 27th: only that cache answers.
        let offline = EngagementRepository(
            apiClient: StaleCacheClient(online: false), modelContainer: container,
            dailyGoalStore: store, sharedState: recorder, readingDayClock: nextDay
        )
        _ = try await offline.fetchDashboardSnapshot()
        let snapshot = try #require(await recorder.published.last)
        #expect(snapshot.confirmedGoalProgressMinutes == nil)
        #expect(snapshot.unknownFields.contains(.goalProgressMinutes))

        let model = DailyGoalModel(
            repository: offline, store: store, sharedState: recorder, readingDayClock: nextDay
        )
        await model.refresh()
        guard case .loaded(let state) = model.loadState else {
            Issue.record("the cached answer must still load, got \(model.loadState)")
            return
        }
        // Today (the 27th) is unknown — no number, no "0 of 10", no nudge to start.
        #expect(state.todayMinutes == nil)
        #expect(state.todayGap == .notReported)
        #expect(state.nudgeMessage == DailyGoalState.unknownMessage(.notReported))
        // The 27th's bar is unknown, not "no reading"...
        let today = try #require(state.weekActivity.last)
        #expect(today.dayKey == "2026-09-27")
        #expect(today.minutesRead == nil)
        #expect(!today.accessibilityLabel.lowercased().contains("no reading"))
        // ...while the 26th, which the server did answer for, keeps its minutes.
        #expect(state.weekActivity.dropLast().last?.minutesRead == 12)
    }
}

// MARK: - Support

/// Serves the deployed shapes while online; offline, every request fails the
/// way the live client reports a missing network.
private final class StaleCacheClient: APIClientProtocol, Sendable {
    private let online: Bool
    init(online: Bool) { self.online = online }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        guard online else { throw AppError.offline }
        let body: Data
        if endpoint.isReviewStats {
            body = DeployedEngagementBody.reviewStats(dueCards: 5)
        } else {
            switch endpoint.path {
            case "/book/me/dashboard": body = DeployedEngagementBody.dashboard(readingDays: ["2026-09-26": 720_000])
            case "/book/me/streak": body = DeployedEngagementBody.streak
            case "/book/me/progress": body = DeployedEngagementBody.emptyProgress
            default: throw AppError.notFound
            }
        }
        return try JSONCoding.decoder.decode(T.self, from: body)
    }
}

private actor StaleCacheRecorder: SharedAppStatePublishing {
    private(set) var published: [SharedAppStateSnapshot] = []

    func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        published.append(snapshot)
    }

    func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        published.append(snapshot)
    }

    func updateGoalState(goalMinutes: Int, progressMinutes: Int?, seal: (any SharedStateWriteSeal)?) async {}
}
