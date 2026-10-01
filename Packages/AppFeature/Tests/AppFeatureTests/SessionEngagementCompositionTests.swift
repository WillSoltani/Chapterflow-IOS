import AuthKit
import CoreKit
@testable import EngagementFeature
import Foundation
import Networking
import Persistence
import SocialFeature
import SwiftData
import SwiftUI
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

    // What the drives DO reach with an active scope is asserted, from the
    // AppModel down to the loaded truth, in `SessionEngagementSceneDriveTests`.
    @Test("with no active scope the scene drives reach nobody, harmlessly")
    func sceneDrivesWithoutAScopeAreHarmless() {
        // The exact calls `AppRootView`'s scenePhase handler makes.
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

        // This owner was assembled without a graph, so it has no W2-SURFACES
        // surfaces; the full list is pinned by the graph-built owner below.
        #expect(destinations.routes == [.streak, .dailyGoal])
        #expect(destinations.offers(.streak))
        #expect(destinations.offers(.dailyGoal))
        // Offered means reachable: a route with no screen behind it is a
        // chevron over nothing.
        #expect(destinations.destination(for: .streak) != nil)
        #expect(destinations.destination(for: .dailyGoal) != nil)
        // The Profile stack a link pushes onto is the shell's own.
        #expect(destinations.router === model.profileRouter)
    }

    // MARK: - (g) W2-SURFACES: every OD-07 surface, owned once per scope (CL-044)

    @Test("Profile offers every OD-07 surface from the session's own models")
    func profileOffersEveryOD07SurfaceFromSessionModels() async throws {
        let graph = try await makeEngagementSeamGraph(urlSession: SurfaceWireURLProtocol.session())
        let owner = makeOwner(graph: graph)
        let surfaces = try #require(owner.engagementSurfaces)

        // One owner per scope; the repository is the graph's, shared with the
        // streak and goal models (so the Today lane reads the same truth).
        #expect(owner.engagementSurfaces === surfaces)
        #expect(surfaces.engagementRepository === graph.engagementRepository)
        // Reopening reuses: the hub hands back the same chapter model.
        #expect(surfaces.chapterApply.model(bookId: "b", chapterNumber: 1)
            === surfaces.chapterApply.model(bookId: "b", chapterNumber: 1))

        // Until the server says an event is running, none is listed.
        #expect(surfaces.profileRoutes == [.badges, .tier, .insightPoints, .journeys, .commitments])
        surfaces.loadProfileFacts()
        await settleOnMain(reason: "the running event") { surfaces.seasonalEvent.activeEvent != nil }
        #expect(surfaces.profileRoutes == [.badges, .tier, .insightPoints, .journeys, .seasonalEvent, .commitments])

        // Every listed and link route builds its screen from this owner.
        let opened: [ProfileRoute] = [.streak, .dailyGoal] + surfaces.profileRoutes
            + SessionEngagementSurfaces.profileLinkRoutes + [.journey(id: "j-habits")]
        for route in opened {
            #expect(destination(route, owner: owner, graph: graph) != nil, "\(route) has no screen")
        }

        // An owner with no surfaces offers Streak and Today's Goal only, and
        // builds nothing it does not offer.
        let bare = SessionFeatureModels(
            scopeID: UUID(), notebook: owner.notebook, reviews: owner.reviews, settings: owner.settings,
            streak: owner.streak, celebrations: owner.celebrations, dailyGoal: owner.dailyGoal,
            dashboard: owner.dashboard
        )
        #expect(destination(.tier, owner: bare, graph: graph) == nil)
        #expect(destination(.streak, owner: bare, graph: graph) != nil)
    }

    @Test("an account switch carries no surface state of account A")
    func accountSwitchCarriesNoSurfaceStateOfAccountA() async throws {
        let graphA = try await makeEngagementSeamGraph(urlSession: SurfaceWireURLProtocol.session())
        let ownerA = makeOwner(graph: graphA)
        let surfacesA = try #require(ownerA.engagementSurfaces)
        surfacesA.tier.load()
        surfacesA.loadProfileFacts()
        await settleOnMain(reason: "account A's tier and event") {
            if case .loaded = surfacesA.tier.loadState { return surfacesA.seasonalEvent.activeEvent != nil }
            return false
        }
        ownerA.endScope()

        let graphB = try await makeEngagementSeamGraph(urlSession: SurfaceWireURLProtocol.session())
        let ownerB = makeOwner(graph: graphB)
        let surfacesB = try #require(ownerB.engagementSurfaces)

        #expect(surfacesB !== surfacesA)
        #expect(surfacesB.tier !== surfacesA.tier)
        #expect(surfacesB.journeysRepository !== surfacesA.journeysRepository)
        #expect(surfacesB.chapterApply.model(bookId: "b", chapterNumber: 1)
            !== surfacesA.chapterApply.model(bookId: "b", chapterNumber: 1))
        // Nothing A loaded is visible under B: no tier, no listed event.
        if case .loaded = surfacesB.tier.loadState {
            Issue.record("account B must not start with account A's tier")
        }
        #expect(surfacesB.seasonalEvent.activeEvent == nil)
        #expect(!surfacesB.profileRoutes.contains(.seasonalEvent))
        // A's celebration record is in A's store under A's account, not B's.
        let keyA = TierModel.celebratedTierKey(account: graphA.context.accountID)
        #expect(graphA.keyValueStore.value(String.self, forKey: keyA) == "analyst")
        #expect(graphB.keyValueStore.value(String.self, forKey: keyA) == nil)
    }

    /// Invariant 26 at the composition seam: the tier guard reads THIS
    /// account's store under THIS account's key, so account A having
    /// celebrated a tier cannot suppress account B's own promotion.
    @Test("the tier celebration guard is per account")
    func tierCelebrationGuardIsPerAccount() async throws {
        let graphA = try await makeEngagementSeamGraph(urlSession: SurfaceWireURLProtocol.session())
        let graphB = try await makeEngagementSeamGraph(urlSession: SurfaceWireURLProtocol.session())
        // A has already celebrated analyst; B last celebrated reader.
        try graphA.keyValueStore.set("analyst", forKey: TierModel.celebratedTierKey(account: graphA.context.accountID))
        try graphB.keyValueStore.set("reader", forKey: TierModel.celebratedTierKey(account: graphB.context.accountID))

        let ownerA = makeOwner(graph: graphA)
        let ownerB = makeOwner(graph: graphB)
        ownerA.engagementSurfaces?.tier.load()
        ownerB.engagementSurfaces?.tier.load()

        // The server says analyst for both: B was promoted, A was not.
        #expect(await firstCelebration(of: ownerB) == .tierUp(newTier: "analyst", previousTier: "reader"))
        #expect(ownerA.celebrations.currentEvent == nil)
    }

    /// OD-07: the standalone dashboard is not a screen. Its model produces the
    /// widgets' snapshot; its view has no production constructor anywhere.
    @Test("the standalone DashboardView has no production constructor")
    func dashboardViewHasNoProductionConstructor() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var scanned = 0
        var offenders: [String] = []
        for top in ["Packages", "ChapterFlow", "ChapterflowWidgets", "SharedExtensionKit"] {
            let base = repoRoot.appending(path: top)
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in files where file.pathExtension == "swift" {
                let path = file.path
                if path.contains("/.build/") || path.contains("/Tests/") { continue }
                scanned += 1
                let text = try String(contentsOf: file, encoding: .utf8)
                var inPreviews = false
                for (index, line) in text.components(separatedBy: "\n").enumerated() {
                    if line.hasPrefix("#Preview") { inPreviews = true }
                    if line.contains("DashboardView("), !inPreviews {
                        offenders.append("\(path.replacingOccurrences(of: repoRoot.path, with: "")):\(index + 1)")
                    }
                }
            }
        }
        #expect(scanned > 500, "the scan must actually read the sources (read \(scanned))")
        #expect(offenders.isEmpty, "DashboardView is constructed outside previews: \(offenders)")
    }
}

// MARK: - W2-SURFACES helpers

@MainActor
private func destination(_ route: ProfileRoute, owner: SessionFeatureModels, graph: SessionPrivateGraph) -> AnyView? {
    AppRootView.profileDestination(
        route,
        models: owner,
        socialRepository: { graph.socialRepository },
        openBook: { _ in },
        returnToProfile: {}
    )
}

/// The deployed tier and running-event bodies, over every other deployed
/// engagement shape ``DeployedEngagementWire`` serves.
final class SurfaceWireURLProtocol: URLProtocol, @unchecked Sendable {
    // `@unchecked`: no stored state; instances are driven by the URL loading system.

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SurfaceWireURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// `GET /book/me/tier`: `me/tier/route.ts:16-36`, `_lib/tier-repo.ts:374-434`.
    static let tier = Data(#"""
    {"currentTier":"analyst","currentTierDisplay":"Analyst","loopsCompleted":31,"avgQuizScore":78,"categoriesExplored":3,
     "nextTier":{"name":"synthesizer","displayName":"Synthesizer","loopsRequired":100,"loopsRemaining":69,"loopsPercent":31,
                 "avgScoreRequired":75,"avgScoreMet":true,"categoriesRequired":5,"categoriesRemaining":2,"categoriesPercent":60},
     "tiers":[{"name":"reader","displayName":"Reader","loopsRequired":0,"avgScoreRequired":0,"categoriesRequired":0,
               "identityStatement":"I'm engaging with ideas","reached":true}]}
    """#.utf8)

    /// `GET /book/events/active`: `events/active/route.ts:16-43`, definition per
    /// `_lib/types.ts:1059-1070`; not joined, so no `participation`.
    static let activeEvents = Data(#"""
    {"events":[{"eventId":"autumn","title":"Autumn Sprint","description":"Ten chapters.","startDate":"2026-09-15T00:00:00.000Z",
     "endDate":"2099-10-15T00:00:00.000Z","books":["b1"],"dailyChapterTarget":2,"targetChapters":10,
     "badge":{"badgeId":"event-autumn","name":"Autumn Reader","icon":"leaf"},"bonusIP":200}]}
    """#.utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path
        let body: Data? = if path.hasSuffix("/book/me/tier") {
            Self.tier
        } else if path.hasSuffix("/book/events/active") {
            Self.activeEvents
        } else {
            DeployedEngagementWire.body(
                forPath: path,
                streak: DeployedEngagementWire.streak(current: 3, lastActiveDate: "2026-09-25")
            )
        }
        if let response = HTTPURLResponse(
            url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: body ?? Data(#"{"error":{"code":"not_found"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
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
    streak: Data = DeployedEngagementWire.streak(current: 3, lastActiveDate: "2026-09-25"),
    urlSession: URLSession = DeployedEngagementURLProtocol.session()
) async throws -> SessionPrivateGraph {
    let config = makeTestValidatedConfig()
    let session = try makeEngagementSeamSession(streak: streak)
    let factory = DefaultSessionScopeFactory(
        config: config,
        apiClientFactory: LiveAPIClientFactory(
            config: config.value,
            session: urlSession,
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
