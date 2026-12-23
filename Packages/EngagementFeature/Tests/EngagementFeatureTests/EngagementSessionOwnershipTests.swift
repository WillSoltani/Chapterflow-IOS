// swiftlint:disable file_length
import Testing
import Foundation
@testable import EngagementFeature
import CoreKit
import DesignSystem
import Models
import Networking
import Persistence
import SwiftData

// MARK: - Test doubles

/// Records what reached the App Group instead of writing the device's group.
private actor RecordingSharedState: SharedAppStatePublishing {
    private(set) var published: [SharedAppStateSnapshot] = []
    private(set) var goalUpdates: [(goal: Int, progress: Int?)] = []

    func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        published.append(snapshot)
    }

    func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {
        published.append(snapshot)
    }

    func updateGoalState(goalMinutes: Int, progressMinutes: Int?, seal: (any SharedStateWriteSeal)?) async {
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

/// Serves the DEPLOYED shapes (`DeployedEngagementBody`). `dueCards: nil`
/// fails the stats request; `gate` holds the dashboard answer until opened.
private func makeDeployedClient(
    readingDays: [String: Int] = ["2026-09-26": 720_000],
    dueCards: Int? = nil,
    gate: Gate? = nil
) -> OwnershipStubClient {
    OwnershipStubClient { endpoint in
        if endpoint.isReviewStats {
            guard let dueCards else { throw AppError.server(code: "internal", message: "down", requestId: nil) }
            return DeployedEngagementBody.reviewStats(dueCards: dueCards)
        }
        switch endpoint.path {
        case "/book/me/dashboard":
            await gate?.wait()
            return DeployedEngagementBody.dashboard(readingDays: readingDays)
        case "/book/me/streak": return DeployedEngagementBody.streak
        case "/book/me/progress": return DeployedEngagementBody.emptyProgress
        // Due mode: `count` is one page's length — must never become the total.
        case "/book/me/reviews": return DeployedEngagementBody.dueReviewPage
        default: throw AppError.notFound
        }
    }
}

/// 14:00 UTC on 2026-09-26, read in UTC: the server's day is the device's.
private let alignedClock = ReadingDayClock.fixed("2026-09-26T14:00:00Z", zone: "UTC")

/// Holds a request until the test opens it.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrived = false

    func wait() async {
        arrived = true
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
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
        // What replaced `dueReviewCount == Dashboard.fixture.dueReviewCount` and
        // `goalProgressMinutes == Dashboard.fixture.todayReadingMinutes`: those
        // pinned values from the canonical dashboard shape no deployed server
        // sends. This stub serves no review stats and no readingDays, so both
        // are UNKNOWN; the continue card is unknown on every publish.
        #expect(snapshot.confirmedDueReviewCount == nil)
        #expect(snapshot.confirmedGoalProgressMinutes == nil)
        #expect(snapshot.unknownFields == [.dueReviewCount, .goalProgressMinutes, .continueReading])
        #expect(snapshot.continueBookId == nil)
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

        // The call the session owner makes as the app leaves the foreground.
        await model.publishSnapshot(within: SessionWorkPermit())
        #expect(await recorder.published.count == 1)
        #expect(await recorder.published.first?.dailyGoalMinutes == accountMinutes)
        #expect(await requests.count(for: "/book/me/dashboard") == 1)

        // A second background publish inside the TTL republishes the same
        // server-confirmed values without asking the network again.
        await model.publishSnapshot(within: SessionWorkPermit())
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
            apiClient: makeDeployedClient(readingDays: ["2026-09-26": 720_000]),
            modelContainer: nil,
            dailyGoalStore: store
        )
        let model = DailyGoalModel(
            repository: repo, store: store, sharedState: recorder, readingDayClock: alignedClock
        )

        await model.refresh()
        let target = DailyGoalStore.tiers.first { $0 != store.dailyGoalMinutes } ?? 30
        model.setGoal(target)

        await settle { await recorder.goalUpdates.count == 1 }
        let updates = await recorder.goalUpdates
        #expect(updates.count == 1)
        #expect(updates.first?.goal == target)
        // Measured, not invented: today's minutes are the server's readingDays
        // row for today (720000 ms), not the canonical fixture's placeholder.
        #expect(updates.first?.progress == 12)
        // And the account's own store carries the new goal.
        #expect(store.dailyGoalMinutes == target)
        #expect(model.goalMinutes == target)
    }

    // MARK: - What the snapshot states (W0-ENGAGE02, invariant 5)

    @Test("the snapshot's due reviews are the server TOTAL, or unknown")
    func snapshotDueReviewCountIsServerTotalOrUnknown() async throws {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let answered = EngagementRepository(
            apiClient: makeDeployedClient(dueCards: 5), modelContainer: nil,
            dailyGoalStore: store, sharedState: recorder, readingDayClock: alignedClock
        )
        _ = try await answered.fetchDashboardSnapshot()
        let known = try #require(await recorder.published.last)
        // The stats total — not the aggregate's placeholder 0, not a page's 20.
        #expect(known.dueReviewCount == 5)
        #expect(known.confirmedDueReviewCount == 5)
        #expect(!known.unknownFields.contains(.dueReviewCount))

        let silent = EngagementRepository(
            apiClient: makeDeployedClient(dueCards: nil), modelContainer: nil,
            dailyGoalStore: store, sharedState: recorder, readingDayClock: alignedClock
        )
        _ = try await silent.fetchDashboardSnapshot()
        let unknown = try #require(await recorder.published.last)
        #expect(unknown.confirmedDueReviewCount == nil)
        #expect(unknown.unknownFields.contains(.dueReviewCount))
    }

    @Test("the snapshot's goal progress is today's recorded minutes, or unknown")
    func snapshotGoalProgressIsTodaysRecordedMinutesOrUnknown() async throws {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        for (clock, expected) in [
            (alignedClock, 12 as Int?),
            // 22:30 in Toronto on the 26th is the 27th in UTC: not the reader's today.
            (ReadingDayClock.fixed("2026-09-27T02:30:00Z", zone: "America/Toronto"), nil),
        ] {
            let repo = EngagementRepository(
                apiClient: makeDeployedClient(readingDays: ["2026-09-26": 720_000, "2026-09-27": 60_000]),
                modelContainer: nil, dailyGoalStore: store, sharedState: recorder, readingDayClock: clock
            )
            _ = try await repo.fetchDashboardSnapshot()
            let snapshot = try #require(await recorder.published.last)
            #expect(snapshot.confirmedGoalProgressMinutes == expected)
            #expect(snapshot.unknownFields.contains(.goalProgressMinutes) == (expected == nil))
            // V4-04: the deployed client's `{"progress":[]}` is a measured
            // "no book in progress", so the card is known empty, not unknown
            // (ContinueReadingCardTests below pins every case).
            #expect(!snapshot.unknownFields.contains(.continueReading) && snapshot.continueBookId == nil)
        }
    }

    /// W6-HONEST-SURFACES, red-team target G (V4-05): the widget states published
    /// minutes until the DEVICE's midnight, so they are published only when the
    /// device's current day is their reading day and ends when it ends.
    @Test("publishSharedState withholds minutes the device day does not own")
    func publishSharedStateWithholdsMinutesTheDeviceDayDoesNotOwn() async throws {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        for (clock, day, expected) in [
            // Control: the device zone is the UTC interim's zone.
            (ReadingDayClock.fixed("2026-07-15T12:00:00Z", zone: "UTC"), "2026-07-15", 12 as Int?),
            // The same date in London, but its day ends an hour before the UTC reading day.
            (ReadingDayClock.fixed("2026-07-15T12:00:00Z", zone: "Europe/London"), "2026-07-15", nil),
            // London equals UTC at 00:30Z on 29 March, and is UTC+1 by the end of its day.
            (ReadingDayClock.fixed("2026-03-29T00:30:00Z", zone: "Europe/London"), "2026-03-29", nil),
        ] {
            let repo = EngagementRepository(
                apiClient: makeDeployedClient(readingDays: [day: 720_000]),
                modelContainer: nil, dailyGoalStore: store, sharedState: recorder, readingDayClock: clock
            )
            _ = try await repo.fetchDashboardSnapshot()
            let snapshot = try #require(await recorder.published.last)
            #expect(snapshot.confirmedGoalProgressMinutes == expected, "\(day) in \(clock.deviceTimeZone().identifier)")
            #expect(snapshot.unknownFields.contains(.goalProgressMinutes) == (expected == nil))
        }
    }

    @Test("a publish whose scope ends before the write lands writes nothing")
    func publishWhoseScopeEndsBeforeTheWriteLandsWritesNothing() async throws {
        let suite = "cf-engagement-seal-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // The real writer, on a real suite, with its real debounce.
        let writer = SharedStateWriter(suiteName: suite, debounceInterval: 0.3)
        let (store, _) = makeAccountGoalStore()
        func repository(_ permit: SessionWorkPermit) -> EngagementRepository {
            EngagementRepository(
                apiClient: makeDeployedClient(dueCards: 5), modelContainer: nil, dailyGoalStore: store,
                sharedState: writer, workPermit: permit, readingDayClock: alignedClock
            )
        }

        let permit = SessionWorkPermit()
        _ = try await repository(permit).fetchDashboardSnapshot()   // asked while the scope is open
        permit.invalidate()                                         // ...and it ends before the flush
        try await Task.sleep(for: .seconds(1))
        #expect(defaults.object(forKey: SharedStateKeys.streakDays) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.dailyGoalMinutes) == nil)
        #expect(defaults.object(forKey: SharedStateKeys.lastUpdated) == nil)

        // The control: the same publish from a live scope lands.
        _ = try await repository(SessionWorkPermit()).fetchDashboardSnapshot()
        for _ in 0..<200 where defaults.object(forKey: SharedStateKeys.streakDays) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(defaults.object(forKey: SharedStateKeys.streakDays) as? Int == 3)
        #expect(defaults.object(forKey: SharedStateKeys.dueReviewCount) as? Int == 5)
    }

    // MARK: - A goal change states only what was measured, only in scope

    @MainActor
    @Test("setGoal on an unloaded model publishes the goal and NO progress")
    func setGoalOnAnUnloadedModelPublishesNoProgress() async {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let model = DailyGoalModel(
            repository: EngagementRepository(apiClient: makeDeployedClient(), modelContainer: nil),
            store: store, sharedState: recorder, readingDayClock: alignedClock
        )

        model.setGoal(20)
        await settle { await recorder.goalUpdates.count == 1 }

        let updates = await recorder.goalUpdates
        #expect(updates.count == 1)
        #expect(updates.first?.goal == 20)
        #expect(updates.first?.progress == nil)
    }

    @MainActor
    @Test("a newer goal change supersedes an older one still waiting to be written")
    func aNewerGoalChangeSupersedesAnOlderOne() async {
        let (store, _) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let model = DailyGoalModel(
            repository: EngagementRepository(apiClient: makeDeployedClient(), modelContainer: nil),
            store: store, sharedState: recorder, readingDayClock: alignedClock
        )

        // Two changes before either write ran: the App Group gets the last one
        // only — never the older goal written after, or alongside, the newer.
        model.setGoal(20)
        model.setGoal(30)
        await settle { await !recorder.goalUpdates.isEmpty }
        try? await Task.sleep(for: .milliseconds(200))

        let written = await recorder.goalUpdates.map(\.goal)
        #expect(written == [30])
        #expect(store.dailyGoalMinutes == 30)
    }

    @MainActor
    @Test("a goal change after the scope ended changes and publishes nothing")
    func goalChangeAfterScopeEndPublishesNothing() async {
        let (store, before) = makeAccountGoalStore()
        let recorder = RecordingSharedState()
        let permit = SessionWorkPermit()
        let model = DailyGoalModel(
            repository: EngagementRepository(apiClient: makeDeployedClient(), modelContainer: nil),
            store: store, sharedState: recorder, workPermit: permit, readingDayClock: alignedClock
        )

        permit.invalidate()
        model.setGoal(DailyGoalStore.tiers.first { $0 != before } ?? 30)
        try? await Task.sleep(for: .milliseconds(200))

        #expect(await recorder.goalUpdates.isEmpty)
        #expect(store.dailyGoalMinutes == before)
    }

    @MainActor
    @Test("a load that lands after the scope ended commits nothing")
    func aLoadThatLandsAfterScopeEndCommitsNothing() async {
        let gate = Gate()
        let permit = SessionWorkPermit()
        let model = DailyGoalModel(
            repository: EngagementRepository(apiClient: makeDeployedClient(gate: gate), modelContainer: nil),
            store: makeAccountGoalStore().store, sharedState: RecordingSharedState(),
            workPermit: permit, readingDayClock: alignedClock
        )

        model.load()
        await settle { await gate.arrived }
        permit.invalidate()          // the scope ends while the dashboard is in flight
        await gate.open()
        try? await Task.sleep(for: .milliseconds(200))

        if case .loading = model.loadState {} else {
            Issue.record("A load answered after scope end must commit nothing, got \(model.loadState)")
        }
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

        let lockScreen = RecordingStreakPresenter()
        model.activityHook = StreakActivityHook(surface: StreakActivitySurface(presenter: lockScreen))
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_790_000_000))
        // Noon: the streak is safe, so the first load puts nothing up.
        model.now = { day.addingTimeInterval(12 * 60 * 60) }
        model.refreshForForeground()
        await settle { if case .loaded = model.loadState { return true } else { return false } }
        #expect(await requests.count(for: "/book/me/streak") == 1)
        #expect(lockScreen.claims.isEmpty)

        // Two foreground returns at 8:30 pm, inside the streak TTL. Only a
        // re-derivation that has RUN TO COMPLETION can put the countdown up,
        // and it does so after its fetch returned — so once the claim is up,
        // every request those returns made has been counted. (Waiting on
        // `streakActivityTruth` proved nothing: the first load had already set
        // it, so a forced fetch per return went unseen.)
        model.now = { day.addingTimeInterval((20 * 60 + 30) * 60) }
        model.refreshForForeground()
        model.refreshForForeground()
        await settle { !lockScreen.claims.isEmpty }

        #expect(lockScreen.claims.map(\.streakDays) == [StreakState.fixture.currentStreak])
        #expect(await requests.count(for: "/book/me/streak") == 1)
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

// MARK: - Continue-reading card (V4-04)

/// V4-04 (OD-17, M18): the App Group publish carries the continue-reading card
/// from what this account's store and the server vouch for, and the card the
/// widget reader checks is the one committed.
@Suite("Continue-reading card from the account store (V4-04)")
@MainActor
struct ContinueReadingCardTests {

    @Test("the most recently opened book is published, described by the account's cached catalog")
    func publishesTheLastOpenedBookFromTheAccountStore() async throws {
        let published = try await publish(progress: Self.twoBooks, catalog: Self.catalog)
        #expect(!published.unknownFields.contains(.continueReading))
        #expect(published.continueBookId == "book-a")
        #expect(published.continueBookTitle == "Deep Work")
        #expect(published.continueBookCoverEmoji == "📘")
        #expect(published.continueBookCoverColor == "#112233")
        #expect(published.continueChapterNumber == 4)
        // 3 of the catalog's 10 chapters: the row carries no total.
        #expect(published.continueProgress == 0.3)
    }

    /// The widget cannot reach the app's cover palette, so a book the server
    /// sent no colour for is published with the colour its cover has in the app.
    @Test("a book without a server colour is published with its own cover colour")
    func publishesTheBooksOwnColour() async throws {
        let published = try await publish(
            progress: Self.twoBooks,
            catalog: #"{"books":[{"id":"book-a","title":"Deep Work","icon":"📘"}]}"#
        )
        #expect(published.continueBookCoverEmoji == "📘")
        #expect(published.continueBookCoverColor == CFCoverPalette.tint(forBook: "book-a").hex)
    }

    @Test("the committed card is the one the widget's reader draws")
    func widgetReaderDrawsThePublishedCard() async throws {
        let published = try await publish(progress: Self.twoBooks, catalog: Self.catalog)
        let suite = "cf-continue-card-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // The repository's publishNow path, through the real writer.
        await SharedStateWriter(suiteName: suite).publishImmediately(published)

        // `readStagedCard` rule 1: the committed digest agrees with the fields
        // read back, so the card is drawn (no cover was staged: nil fingerprint).
        let read = SharedStateReader(suiteName: suite).load()
        #expect(read.continueBookId == "book-a" && read.continueBookTitle == "Deep Work")
        #expect(read.continueChapterNumber == 4 && read.continueProgress == 0.3)
        let committed = defaults.string(forKey: SharedStateKeys.continueIdentityStamp)
        #expect(committed != nil && committed == read.continueIdentityStamp)
        let unknown = defaults.stringArray(forKey: SharedStateKeys.unknownFields) ?? []
        #expect(!unknown.contains(SharedAppStateUnknownField.continueReading.rawValue))
    }

    @Test("a book no cached catalog row describes stays unknown")
    func noRowCanVouchStaysUnknown() async throws {
        // The catalog does not list the last-opened book.
        let missing = try await publish(progress: Self.twoBooks, catalog: #"{"books":[{"bookId":"book-b","title":"Other"}]}"#)
        #expect(missing.unknownFields.contains(.continueReading) && missing.continueBookId == nil)
        // No catalog cached at all.
        let none = try await publish(progress: Self.twoBooks, catalog: nil)
        #expect(none.unknownFields.contains(.continueReading) && none.continueBookId == nil)
        // A row without a title cannot be drawn as a card.
        let untitled = try await publish(progress: Self.twoBooks, catalog: #"{"books":[{"bookId":"book-a"}]}"#)
        #expect(untitled.unknownFields.contains(.continueReading) && untitled.continueBookId == nil)
    }

    @Test("an order nobody measured stays unknown")
    func unmeasuredOrderStaysUnknown() async throws {
        let untimed = #"""
        {"books":[{"bookId":"book-a","currentChapterNumber":4,"completedChapters":[1,2,3],"lastOpenedAt":"2026-09-26T13:00:00.000Z"},
                  {"bookId":"book-b","currentChapterNumber":2,"completedChapters":[1]}]}
        """#
        let published = try await publish(progress: untimed, catalog: Self.catalog)
        #expect(published.unknownFields.contains(.continueReading) && published.continueBookId == nil)

        let tied = #"""
        {"books":[{"bookId":"book-a","currentChapterNumber":4,"lastOpenedAt":"2026-09-26T13:00:00Z"},
                  {"bookId":"book-b","currentChapterNumber":2,"lastOpenedAt":"2026-09-26T13:00:00.000Z"}]}
        """#
        let tie = try await publish(progress: tied, catalog: Self.catalog)
        #expect(tie.unknownFields.contains(.continueReading) && tie.continueBookId == nil)
    }

    @Test("no book in progress at all is a measured empty card, not unknown")
    func noProgressIsKnownEmpty() async throws {
        let published = try await publish(progress: #"{"books":[]}"#, catalog: Self.catalog)
        #expect(!published.unknownFields.contains(.continueReading))
        #expect(published.continueBookId == nil && !published.hasContinueReading)
    }

    // MARK: - Fixtures

    /// `GET /book/me/progress`, deployed shape (`me/progress/route.ts:40-53`):
    /// `book-a` opened after `book-b`, no `totalChapters` on the rows.
    static let twoBooks = #"""
    {"summary":{},"books":[
     {"bookId":"book-b","currentChapterNumber":2,"completedChapters":[1],"lastOpenedAt":"2026-09-20T10:00:00Z"},
     {"bookId":"book-a","currentChapterNumber":4,"completedChapters":[1,2,3],"lastOpenedAt":"2026-09-26T13:00:00.000Z"}]}
    """#

    /// The catalog `LiveLibraryRepository` caches under `library.catalog.v1`.
    static let catalog = #"""
    {"books":[
     {"bookId":"book-a","title":"Deep Work","cover":{"emoji":"📘","color":"#112233"},"chapterCount":10},
     {"bookId":"book-b","title":"Atomic Habits","chapterCount":8}]}
    """#

    // MARK: - Helpers

    private func publish(progress: String, catalog: String?) async throws -> SharedAppStateSnapshot {
        let schema = Schema([CachedKeyValue.self])
        let container = try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        if let catalog {
            let context = ModelContext(container)
            context.insert(CachedKeyValue(key: "library.catalog.v1", value: catalog))
            try context.save()
        }
        let store = DailyGoalStore(
            defaults: UserDefaults(suiteName: "cf-continue-goal-\(UUID().uuidString)"),
            keyPrefix: "account.continue."
        )
        let recorder = ContinueCardRecorder()
        let client = ContinueCardClient { endpoint in
            if endpoint.isReviewStats { return DeployedEngagementBody.reviewStats(dueCards: 2) }
            switch endpoint.path {
            case "/book/me/dashboard": return DeployedEngagementBody.dashboard()
            case "/book/me/streak": return DeployedEngagementBody.streak
            case "/book/me/progress": return Data(progress.utf8)
            default: throw AppError.notFound
            }
        }
        _ = try await EngagementRepository(
            apiClient: client, modelContainer: container, dailyGoalStore: store,
            sharedState: recorder, readingDayClock: .fixed("2026-09-26T14:00:00Z", zone: "UTC")
        ).fetchDashboardSnapshot()
        return try #require(await recorder.published.last)
    }

    @Test("the catalog key matches the one LiveLibraryRepository writes")
    func catalogKeyMatchesTheLibraryWriter() throws {
        let library = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("LibraryFeature/Sources/LibraryFeature/Repository/LiveLibraryRepository.swift"),
            encoding: .utf8
        )
        #expect(library.contains(#"static let catalogCacheKey = "library.catalog.v1""#))
    }
}

private final class ContinueCardClient: APIClientProtocol, Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    init(handler: @escaping Handler) { self.handler = handler }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try JSONCoding.decoder.decode(T.self, from: try await handler(endpoint))
    }
}

private actor ContinueCardRecorder: SharedAppStatePublishing {
    private(set) var published: [SharedAppStateSnapshot] = []
    func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async { published.append(snapshot) }
    func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async { published.append(snapshot) }
    func updateGoalState(goalMinutes: Int, progressMinutes: Int?, seal: (any SharedStateWriteSeal)?) async {}
}
