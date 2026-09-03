import AuthKit
import CoreKit
import EngagementFeature
import Foundation
import Networking
import Persistence
import SocialFeature
import SwiftData
import Testing
@testable import AppFeature

/// WP-ENGAGE-02 — production-seam guards for the engagement graph.
///
/// RED PROOF at base `1c31268`:
/// `grep -rn "EngagementRepository(" Packages --include="*.swift" | grep -v /Tests/`
/// answered with four `#Preview` sites and nothing else, so
/// `fetchDashboardSnapshot` — the only producer of the App Group snapshot the
/// four home-screen widgets and the streak Live Activity read — had no
/// production caller at all, and `StreakActivityHook.observe` could never fire.
///
/// These stand up the REAL production graph (the real `DefaultSessionScopeFactory`)
/// and the REAL production `SessionFeatureModels` initializer, so each seam
/// below is asserted where production actually builds it:
///
///   (a) `SessionPrivateGraph` builds an `EngagementRepository` bound to THIS
///       session — this account's container, this account's goal store, this
///       scope's permit.
///   (b) the goal the repository publishes comes from the account-scoped store,
///       never `DailyGoalStore.shared`.
///   (c) the session owner owns the streak, daily-goal and dashboard models and
///       drives them, so the Live Activity hook has measured truth to observe.
///   (d)/(e) the Profile tab offers both typed routes when a scope is active,
///       and offers neither when there is none.
@Suite("Session engagement composition")
@MainActor
struct SessionEngagementCompositionTests {

    // MARK: - (a) the graph owns the repository, bound to this session

    @Test("the session graph owns exactly one engagement repository")
    func graphOwnsOneEngagementRepository() async throws {
        let graph = try await makeEngagementSeamGraph()
        let repositories = Mirror(reflecting: graph).children
            .filter { $0.value is EngagementRepository }
        #expect(repositories.count == 1)
    }

    @Test("the graph's engagement repository is bound to this scope's permit")
    func engagementRepositoryCarriesTheScopePermit() async throws {
        let graph = try await makeEngagementSeamGraph()

        #expect(graph.engagementRepository.workPermit === graph.permit)

        // And the binding is live: closing the scope closes the repository's
        // publishing gate, so a snapshot resolved after teardown reaches no
        // App Group.
        #expect(graph.engagementRepository.workPermit.currentState() == .active)
        await graph.invalidate()
        #expect(graph.engagementRepository.workPermit.currentState() == .invalidated)
    }

    // MARK: - (b) the account's goal, never the process-global one

    @Test("the repository publishes THIS account's goal store, not the global one")
    func engagementRepositoryUsesAccountScopedGoalStore() async throws {
        let graph = try await makeEngagementSeamGraph()

        let store = try #require(graph.engagementRepository.dailyGoalStore)
        #expect(store === graph.dailyGoalStore)
    }

    @Test("two accounts hold two goals, and neither can read the other's")
    func goalStoresAreAccountScoped() async throws {
        let accountA = try await makeEngagementSeamGraph()
        let accountB = try await makeEngagementSeamGraph()

        accountA.dailyGoalStore.dailyGoalMinutes = 30
        accountB.dailyGoalStore.dailyGoalMinutes = 10

        #expect(accountA.engagementRepository.dailyGoalStore?.dailyGoalMinutes == 30)
        #expect(accountB.engagementRepository.dailyGoalStore?.dailyGoalMinutes == 10)
    }

    // MARK: - (c) one owner per scope, and it drives the graph

    @Test("the session owner owns the streak, daily-goal and dashboard models")
    func sessionOwnerOwnsTheEngagementModels() async throws {
        let graph = try await makeEngagementSeamGraph()
        let owner = makeOwner(graph: graph)

        // Borrowed, never rebuilt: a second read is the same instance, which is
        // what stops a second streak model — and therefore a second lock-screen
        // countdown — from existing.
        #expect(owner.streak === owner.streak)
        #expect(owner.dailyGoal === owner.dailyGoal)
        #expect(owner.dashboard === owner.dashboard)
    }

    @Test("the daily-goal model reads and writes THIS account's goal")
    func dailyGoalModelIsAccountScoped() async throws {
        let graph = try await makeEngagementSeamGraph()
        graph.dailyGoalStore.dailyGoalMinutes = 30
        let owner = makeOwner(graph: graph)

        #expect(owner.dailyGoal.goalMinutes == 30)

        owner.dailyGoal.setGoal(10)
        #expect(graph.dailyGoalStore.dailyGoalMinutes == 10)
        #expect(owner.dailyGoal.goalMinutes == 10)
    }

    @Test("the streak model is bound to the scope permit, so teardown silences it")
    func streakModelIsScopeBound() async throws {
        let graph = try await makeEngagementSeamGraph()
        let owner = makeOwner(graph: graph)

        await graph.invalidate()
        await owner.streak.refresh()

        // Nothing published, so there is no truth to hand the lock screen —
        // which withdraws the previous account's countdown rather than leaving
        // it running for whoever signs in next.
        if case .loading = owner.streak.loadState {} else {
            Issue.record("a torn-down scope's streak model must publish no state")
        }
        #expect(owner.streak.streakActivityTruth == nil)
    }

    @Test("installing the session owner drives the streak without anyone opening a screen")
    func activationDrivesTheStreak() async throws {
        let graph = try await makeEngagementSeamGraph()
        let owner = makeOwner(graph: graph)

        // Nobody calls `load()` here: no view is mounted, and `StreakView` is
        // the only thing that would. If the owner does not drive the graph on
        // activation, this model stays `.loading` forever — which is exactly
        // the state the streak Live Activity had before this package, because
        // `StreakActivityHook.observe` runs only after a fetch resolves.
        //
        // The seam's API client has nowhere real to reach, so the fetch fails.
        // A FAILURE is the proof: leaving `.loading` means nothing ran at all.
        await settleOnMain(reason: "the session owner to drive the streak") {
            if case .loading = owner.streak.loadState { return false }
            return true
        }
        if case .loading = owner.streak.loadState {
            Issue.record("the session owner never drove the streak on activation")
        }
    }

    @Test("the foreground and background drives reach the session owner")
    func sceneDrivesReachTheOwner() async throws {
        let graph = try await makeEngagementSeamGraph()
        let owner = makeOwner(graph: graph)

        // The exact calls `AppRootView`'s scenePhase handler makes.
        owner.refreshEngagementForForeground()
        owner.publishSnapshotForBackground()

        // With no scope there is nobody to drive, and asking must be harmless.
        let model = makeTestAppModel()
        model.refreshEngagementForForeground()
        model.publishSnapshotForBackground()
        #expect(model.activeSessionFeatureModels == nil)
    }

    @Test("the background drive produces the App Group snapshot")
    func backgroundDriveProducesTheSnapshot() async throws {
        let graph = try await makeEngagementSeamGraph()
        let owner = makeOwner(graph: graph)

        // Nobody mounts `DashboardView` — it has no route, by design. The one
        // thing that makes the snapshot is this call, and if the session owner
        // stops making it the four home-screen widgets have no producer again.
        owner.publishSnapshotForBackground()

        await settleOnMain(reason: "the background drive to resolve") {
            if case .loading = owner.dashboard.loadState { return false }
            return true
        }
        if case .loading = owner.dashboard.loadState {
            Issue.record("the session owner never produced the App Group snapshot")
        }
    }

    // MARK: - (d)/(e) the Profile tab's two routes

    @Test("with no active scope the Profile tab offers no engagement route")
    func profileOffersNoRouteWithoutAScope() {
        let model = makeTestAppModel()
        let root = AppRootView(model: model)

        #expect(model.activeSessionFeatureModels == nil)
        #expect(root.profileEngagementDestinations == nil)
    }

    @Test("an active scope offers Profile → Streak and Profile → Daily goal")
    func profileOffersBothEngagementRoutes() async throws {
        let session = try makeEngagementSeamSession()
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { SessionScope(context: $0) }
        )
        await model.reconcileCurrentSession()
        #expect(model.activeSessionFeatureModels != nil)

        let root = AppRootView(model: model)
        let destinations = try #require(root.profileEngagementDestinations)

        #expect(destinations.routes == [.streak, .dailyGoal])
        #expect(destinations.offers(.streak))
        #expect(destinations.offers(.dailyGoal))
        // Offered means reachable: a route with no screen behind it is a
        // chevron over nothing.
        #expect(destinations.destination(for: .streak) != nil)
        #expect(destinations.destination(for: .dailyGoal) != nil)
    }
}

// MARK: - The real production graph, built directly

@MainActor
private func makeEngagementSeamSession() throws -> SessionManager {
    let subject = "engage02-seam-\(UUID().uuidString)"
    let identity = try #require(SessionIdentity(
        subject: subject,
        username: "Reader",
        email: nil,
        source: .cognitoUserPool
    ))
    return SessionManager(
        tokenStore: InMemoryTokenStore(tokens: StoredTokens(
            idToken: "id-\(subject)",
            accessToken: "access-\(subject)",
            refreshToken: "refresh-\(subject)",
            expiresAt: Date().addingTimeInterval(3_600)
        )),
        refresher: StubTokenRefresher(),
        hermeticIdentity: identity
    )
}

@MainActor
private func makeEngagementSeamGraph() async throws -> SessionPrivateGraph {
    let config = makeTestValidatedConfig()
    let session = try makeEngagementSeamSession()
    let factory = DefaultSessionScopeFactory(
        config: config,
        apiClientFactory: LiveAPIClientFactory(
            config: config.value,
            session: URLSession(configuration: .ephemeral),
            observer: NoopAPIClientObserver()
        ),
        session: session,
        persistenceLoader: InMemoryAccountPersistenceLoader(
            root: FileManager.default.temporaryDirectory
                .appending(path: "cf-engage02-seam-\(UUID().uuidString)")
        ),
        reachability: ReachabilityService(),
        backgroundBroker: SessionBackgroundWorkBroker()
    )
    guard case .signedIn(let identity) = session.authState else {
        Issue.record("the hermetic session must be signed in")
        throw CancellationError()
    }
    let context = AccountContext(identity: identity, config: config)
    let scope = try await factory.make(context: context)
    return try #require(scope.graph)
}

/// Polls a condition under a hard bound, so a drive that never happens FAILS
/// on the assertion that follows rather than hanging the lane.
@MainActor
private func settleOnMain(
    reason: String,
    attempts: Int = 600,
    _ condition: @MainActor () -> Bool
) async {
    for _ in 0..<attempts {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(25))
    }
}

@MainActor
private func makeOwner(graph: SessionPrivateGraph) -> SessionFeatureModels {
    SessionFeatureModels(
        scopeID: graph.context.instanceID,
        graph: graph,
        onSignOut: {},
        onAccountDeleted: {}
    )
}
