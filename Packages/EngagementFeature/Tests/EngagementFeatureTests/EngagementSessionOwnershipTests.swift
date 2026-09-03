import Testing
import Foundation
@testable import EngagementFeature
import CoreKit
import Models
import Networking
import Persistence

// MARK: - Test doubles

/// Records what reached the App Group instead of writing the device's group.
private actor RecordingSharedState: SharedAppStatePublishing {
    private(set) var published: [SharedAppStateSnapshot] = []
    private(set) var goalUpdates: [(goal: Int, progress: Int)] = []

    func publish(_ snapshot: SharedAppStateSnapshot) async {
        published.append(snapshot)
    }

    func updateGoalState(goalMinutes: Int, progressMinutes: Int) async {
        goalUpdates.append((goalMinutes, progressMinutes))
    }
}

private final class OwnershipStubClient: APIClientProtocol, Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    init(handler: @escaping Handler) { self.handler = handler }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let data = try await handler(endpoint)
        do {
            return try JSONCoding.decoder.decode(T.self, from: data)
        } catch {
            throw AppError.decoding(error)
        }
    }
}

private func makeOwnershipClient(
    dashboard: Dashboard = .fixture,
    streak: StreakState = .fixture
) -> OwnershipStubClient {
    OwnershipStubClient { endpoint in
        switch endpoint.path {
        case "/book/me/dashboard":
            return try JSONCoding.encoder.encode(DashboardResponse(dashboard: dashboard))
        case "/book/me/streak":
            return try JSONCoding.encoder.encode(StreakResponse(streak: streak))
        case "/book/me/progress":
            return try JSONCoding.encoder.encode(ProgressOverviewResponse(progress: .fixture))
        default:
            throw AppError.notFound
        }
    }
}

/// An account-scoped goal store holding a tier the process-global store is NOT
/// holding, so "which store answered" is decidable from the published value
/// alone — and stays decidable however the host's real defaults are set.
private func makeAccountGoalStore() -> (store: DailyGoalStore, minutes: Int) {
    let store = DailyGoalStore(
        defaults: UserDefaults(suiteName: "cf-engagement-ownership-\(UUID().uuidString)"),
        keyPrefix: "account.test."
    )
    let globalMinutes = DailyGoalStore.shared.dailyGoalMinutes
    let distinct = DailyGoalStore.tiers.first { $0 != globalMinutes } ?? DailyGoalStore.defaultGoalMinutes
    store.dailyGoalMinutes = distinct
    return (store, distinct)
}

// MARK: - Tests

@Suite("Engagement session ownership")
struct EngagementSessionOwnershipTests {

    @Test("the published snapshot carries THIS account's goal, never the global store's")
    func publishedGoalIsAccountScoped() async throws {
        let (store, accountMinutes) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let repo = EngagementRepository(
            apiClient: makeOwnershipClient(),
            modelContainer: nil,
            dailyGoalStore: store,
            sharedState: recorder
        )

        _ = try await repo.fetchDashboardSnapshot()

        let published = await recorder.published
        #expect(published.count == 1)
        let snapshot = try #require(published.first)
        #expect(snapshot.dailyGoalMinutes == accountMinutes)
        #expect(snapshot.dailyGoalMinutes != DailyGoalStore.shared.dailyGoalMinutes)
    }

    @Test("the snapshot states the streak and continue-reading values the server confirmed")
    func publishedSnapshotStatesMeasuredTruth() async throws {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let repo = EngagementRepository(
            apiClient: makeOwnershipClient(),
            modelContainer: nil,
            dailyGoalStore: store,
            sharedState: recorder
        )

        _ = try await repo.fetchDashboardSnapshot()

        let snapshot = try #require(await recorder.published.first)
        #expect(snapshot.streakDays == StreakState.fixture.currentStreak)
        #expect(snapshot.longestStreak == StreakState.fixture.longestStreak)
        #expect(snapshot.streakShieldsHeld == StreakState.fixture.streakShieldsHeld)
        #expect(snapshot.dueReviewCount == Dashboard.fixture.dueReviewCount)
        #expect(snapshot.goalProgressMinutes == Dashboard.fixture.todayReadingMinutes)
    }

    @MainActor
    @Test("the dashboard model publishes the snapshot without forcing a fetch")
    func snapshotPublishIsTTLRationed() async {
        let requests = RequestCounter()
        let (store, accountMinutes) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let client = OwnershipStubClient { endpoint in
            await requests.record(endpoint.path)
            switch endpoint.path {
            case "/book/me/dashboard":
                return try JSONCoding.encoder.encode(DashboardResponse(dashboard: .fixture))
            case "/book/me/streak":
                return try JSONCoding.encoder.encode(StreakResponse(streak: .fixture))
            case "/book/me/progress":
                return try JSONCoding.encoder.encode(ProgressOverviewResponse(progress: .fixture))
            default:
                throw AppError.notFound
            }
        }
        let model = DashboardModel(
            repository: EngagementRepository(
                apiClient: client,
                modelContainer: nil,
                dailyGoalStore: store,
                sharedState: recorder
            )
        )

        model.publishSnapshot()
        await settle { await recorder.published.count == 1 }
        #expect(await recorder.published.first?.dailyGoalMinutes == accountMinutes)
        #expect(await requests.count(for: "/book/me/dashboard") == 1)

        // A second background publish inside the TTL republishes the same
        // server-confirmed values without asking the network again.
        model.publishSnapshot()
        await settle { await recorder.published.count == 2 }
        #expect(await recorder.published.count == 2)
        #expect(await requests.count(for: "/book/me/dashboard") == 1)
    }

    @Test("a repository with no account-scoped goal store publishes nothing at all")
    func noAccountStoreMeansNoPublish() async throws {
        let recorder = RecordingSharedState()
        let repo = EngagementRepository(
            apiClient: makeOwnershipClient(),
            modelContainer: nil,
            dailyGoalStore: nil,
            sharedState: recorder
        )

        _ = try await repo.fetchDashboardSnapshot()

        #expect(await recorder.published.isEmpty)
    }

    @Test("a fetch that completes after the scope ended publishes nothing")
    func lateFetchPublishesNothing() async throws {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let permit = SessionWorkPermit()
        let repo = EngagementRepository(
            apiClient: makeOwnershipClient(),
            modelContainer: nil,
            dailyGoalStore: store,
            sharedState: recorder,
            workPermit: permit
        )

        permit.invalidate()
        _ = try await repo.fetchDashboardSnapshot()

        #expect(await recorder.published.isEmpty)
    }

    @Test("a quiesced scope publishes nothing, and resuming it publishes again")
    func quiescedScopePublishesNothingUntilResumed() async throws {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let permit = SessionWorkPermit()
        let repo = EngagementRepository(
            apiClient: makeOwnershipClient(),
            modelContainer: nil,
            dailyGoalStore: store,
            sharedState: recorder,
            workPermit: permit
        )

        permit.quiesce()
        _ = try await repo.fetchDashboardSnapshot(forceRefresh: true)
        #expect(await recorder.published.isEmpty)

        permit.resume()
        _ = try await repo.fetchDashboardSnapshot(forceRefresh: true)
        #expect(await recorder.published.count == 1)
    }

    // MARK: - A goal change reaches the App Group

    @MainActor
    @Test("changing the goal publishes THIS account's new goal to the App Group")
    func goalChangePublishesToTheAppGroup() async {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let repo = EngagementRepository(
            apiClient: makeOwnershipClient(),
            modelContainer: nil,
            dailyGoalStore: store
        )
        let model = DailyGoalModel(repository: repo, store: store, sharedState: recorder)

        await model.refresh()
        let target = DailyGoalStore.tiers.first { $0 != store.dailyGoalMinutes } ?? 30
        model.setGoal(target)

        await settle { await recorder.goalUpdates.count == 1 }
        let updates = await recorder.goalUpdates
        #expect(updates.count == 1)
        #expect(updates.first?.goal == target)
        // Measured, not invented: today's minutes are the server's answer.
        #expect(updates.first?.progress == Dashboard.fixture.todayReadingMinutes)
        // And the account's own store carries the new goal.
        #expect(store.dailyGoalMinutes == target)
        #expect(model.goalMinutes == target)
    }

    // MARK: - StreakModel scope boundary

    @MainActor
    @Test("a streak that arrives after the scope ended is never published as truth")
    func streakAfterScopeEndPublishesNoTruth() async {
        let permit = SessionWorkPermit()
        let model = makeStreakModel(permit: permit, suite: "cf-streak-scope")

        permit.invalidate()
        await model.refresh()

        // Nothing landed in state, so there is no truth to hand the lock screen
        // — which is what withdraws the previous account's countdown instead of
        // letting it keep running for whoever signs in next.
        if case .loading = model.loadState {} else {
            Issue.record("A model whose scope ended must not publish streak state")
        }
        #expect(model.streakActivityTruth == nil)
    }

    @MainActor
    @Test("a live scope loads the streak and has truth to state to the lock screen")
    func liveScopeStatesActivityTruth() async {
        let model = makeStreakModel(permit: SessionWorkPermit(), suite: "cf-streak-live")

        await model.refresh()

        guard case .loaded(let streak) = model.loadState else {
            Issue.record("A live scope must load the streak")
            return
        }
        #expect(streak.currentStreak == StreakState.fixture.currentStreak)
        let truth = model.streakActivityTruth
        #expect(truth?.streakDays == StreakState.fixture.currentStreak)
    }

    @MainActor
    @Test("the foreground refresh re-states the truth without forcing a network fetch")
    func foregroundRefreshIsTTLRationed() async {
        let requests = RequestCounter()
        let client = OwnershipStubClient { endpoint in
            await requests.record(endpoint.path)
            switch endpoint.path {
            case "/book/me/streak":
                return try JSONCoding.encoder.encode(StreakResponse(streak: .fixture))
            default:
                throw AppError.notFound
            }
        }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil, dailyGoalStore: nil)
        let model = StreakModel(
            repository: repo,
            celebrationPresenter: CelebrationPresenter(),
            userDefaults: makeSuite("cf-streak-fg")
        )

        model.refreshForForeground()
        await settle { if case .loaded = model.loadState { return true } else { return false } }
        #expect(await requests.count(for: "/book/me/streak") == 1)

        // Two more foreground returns inside the streak TTL. The repository
        // answers from memory, so the countdown is re-derived against the new
        // wall clock while the network is asked for nothing.
        model.refreshForForeground()
        model.refreshForForeground()
        await settle { model.streakActivityTruth != nil }

        #expect(await requests.count(for: "/book/me/streak") == 1)
        #expect(model.streakActivityTruth != nil)
    }
}

// MARK: - Support

@MainActor
private func makeStreakModel(permit: SessionWorkPermit, suite: String) -> StreakModel {
    StreakModel(
        repository: EngagementRepository(
            apiClient: makeOwnershipClient(),
            modelContainer: nil,
            dailyGoalStore: nil
        ),
        celebrationPresenter: CelebrationPresenter(),
        userDefaults: makeSuite(suite),
        workPermit: permit
    )
}

private func makeSuite(_ name: String) -> UserDefaults {
    UserDefaults(suiteName: "\(name)-\(UUID().uuidString)") ?? .standard
}

private actor RequestCounter {
    private var paths: [String: Int] = [:]
    func record(_ path: String) { paths[path, default: 0] += 1 }
    func count(for path: String) -> Int { paths[path] ?? 0 }
}

/// Polls a condition under a hard bound, so a gate that never becomes true
/// FAILS on its assertion rather than hanging the lane.
@MainActor
private func settle(
    attempts: Int = 200,
    until condition: @MainActor () async -> Bool
) async {
    for _ in 0..<attempts {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}
