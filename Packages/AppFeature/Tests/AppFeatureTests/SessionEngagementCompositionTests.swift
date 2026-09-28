import AuthKit
import CoreKit
@testable import EngagementFeature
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

    @Test("activation loads the streak from the deployed shape, without anyone opening a screen")
    func activationLoadsTheStreakFromTheDeployedShape() async throws {
        let graph = try await makeEngagementSeamGraph(
            streak: DeployedEngagementWire.streak(current: 3, lastActiveDate: "2026-09-25")
        )
        let owner = makeOwner(graph: graph)

        // Nobody calls `load()` here: no view is mounted, and `StreakView` is
        // the only thing that would. If the owner does not drive the graph on
        // activation, this model stays `.loading` forever — the state the
        // streak Live Activity had before this package.
        //
        // The graph's REAL networking stack is answered with what the deployed
        // `me/streak/route.ts:29-43` sends, so the drive must end in the
        // server's number. A failed fetch fails this test (invariant 18).
        await settleOnMain(reason: "the session owner to load the streak") {
            if case .loaded = owner.streak.loadState { return true }
            return false
        }
        guard case .loaded(let streak) = owner.streak.loadState else {
            Issue.record("activation must LOAD the deployed streak, got \(owner.streak.loadState)")
            return
        }
        #expect(streak.currentStreak == 3)
        #expect(streak.lastActivityDate == "2026-09-25")
        #expect(streak.streakShieldsHeld == 1)
    }

    // MARK: - (f) one celebration presenter per scope, per-account guard (CL-045, OD-07)

    @Test("the session owns one presenter, and a streak milestone reaches it")
    func sessionOwnsOnePresenterAndAStreakMilestoneReachesIt() async throws {
        let graph = try await makeEngagementSeamGraph(
            streak: DeployedEngagementWire.streak(current: 7, lastActiveDate: MilestoneDay.today)
        )
        let owner = makeOwner(graph: graph)
        owner.streak.now = { MilestoneDay.noon }

        #expect(Mirror(reflecting: owner).children.filter { $0.value is CelebrationPresenter }.count == 1)
        let drawn = await firstCelebration(of: owner)
        // The presenter the shell draws is the one the streak model enqueued into.
        #expect(drawn == .streakMilestone(streak: 7))
    }

    @Test("the once-a-day celebration guard is per account")
    func celebrationGuardIsPerAccount() async throws {
        let milestone = DeployedEngagementWire.streak(current: 7, lastActiveDate: MilestoneDay.today)
        let accountA = makeOwner(graph: try await makeEngagementSeamGraph(streak: milestone))
        accountA.streak.now = { MilestoneDay.noon }
        #expect(await firstCelebration(of: accountA) == .streakMilestone(streak: 7))

        // Same device, same day, another account's own milestone: A having
        // celebrated today must not suppress it.
        let accountB = makeOwner(graph: try await makeEngagementSeamGraph(streak: milestone))
        accountB.streak.now = { MilestoneDay.noon }
        #expect(await firstCelebration(of: accountB) == .streakMilestone(streak: 7))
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
            if case .loaded = owner.dashboard.loadState { return true }
            return false
        }
        // Loaded from the deployed aggregate, streak and review stats — a
        // failed fetch is not a drive that produced anything (invariant 18).
        guard case .loaded(let snapshot) = owner.dashboard.loadState else {
            Issue.record("the background drive must produce the snapshot, got \(owner.dashboard.loadState)")
            return
        }
        #expect(snapshot.streak.currentStreak == 3)
        #expect(snapshot.dueReviewTotal == 5)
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
private func makeEngagementSeamSession(
    streak: Data = DeployedEngagementWire.streak(current: 3, lastActiveDate: "2026-09-25")
) throws -> SessionManager {
    let subject = "engage02-seam-\(UUID().uuidString)"
    // The live stack sends the id token as the bearer, and the session hands
    // one out only when its `sub` is this account's.
    let idToken = seamIDToken(subject: subject)
    // This account's requests are answered with deployed shapes, and this
    // account's streak (`DeployedEngagementURLProtocol`).
    DeployedEngagementURLProtocol.register(bearer: idToken, streak: streak)
    let identity = try #require(SessionIdentity(
        subject: subject,
        username: "Reader",
        email: nil,
        source: .cognitoUserPool
    ))
    return SessionManager(
        tokenStore: InMemoryTokenStore(tokens: StoredTokens(
            idToken: idToken,
            accessToken: "access-\(subject)",
            refreshToken: "refresh-\(subject)",
            expiresAt: Date().addingTimeInterval(3_600)
        )),
        refresher: StubTokenRefresher(),
        hermeticIdentity: identity
    )
}

@MainActor
func makeEngagementSeamGraph(
    streak: Data = DeployedEngagementWire.streak(current: 3, lastActiveDate: "2026-09-25")
) async throws -> SessionPrivateGraph {
    let config = makeTestValidatedConfig()
    let session = try makeEngagementSeamSession(streak: streak)
    let factory = DefaultSessionScopeFactory(
        config: config,
        apiClientFactory: LiveAPIClientFactory(
            config: config.value,
            session: DeployedEngagementURLProtocol.session(),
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
func settleOnMain(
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
func makeOwner(graph: SessionPrivateGraph) -> SessionFeatureModels {
    SessionFeatureModels(
        scopeID: graph.context.instanceID,
        graph: graph,
        onSignOut: {},
        onAccountDeleted: {}
    )
}

/// Noon on a fixed day, read in the calendar `StreakModel` reads.
private enum MilestoneDay {
    static let noon = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_790_000_000))
        .addingTimeInterval(12 * 60 * 60)
    static let today = StreakModel.iso8601String(from: noon)
}

/// The first celebration the owner's presenter shows, or `nil` if none within
/// the bound. Sampled while it is on screen: the presenter auto-advances.
@MainActor
private func firstCelebration(of owner: SessionFeatureModels) async -> CelebrationEvent? {
    var drawn: CelebrationEvent?
    await settleOnMain(reason: "a celebration") {
        drawn = drawn ?? owner.celebrations.currentEvent
        return drawn != nil
    }
    return drawn
}

/// An unsigned JWT whose `sub` is `subject` — all `UserProfile.from(idToken:)`
/// reads before the session hands the token to the live client.
private func seamIDToken(subject: String) -> String {
    func encoded(_ json: String) -> String {
        Data(json.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return encoded(#"{"alg":"none","typ":"JWT"}"#) + "." + encoded(#"{"sub":"\#(subject)","name":"Reader"}"#) + ".unsigned"
}
