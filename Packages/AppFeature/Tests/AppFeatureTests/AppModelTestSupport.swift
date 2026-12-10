import AuthKit
import CoreKit
import EngagementFeature
import Foundation
import Networking
import os
import Persistence
import SettingsFeature
@testable import AppFeature

@MainActor
func makeTestAppModel(session injectedSession: SessionManager? = nil) -> AppModel {
    let validated = makeTestValidatedConfig()

    do {
        let persistence = try makeTestPersistenceResources()
        let authService = AuthService(config: validated.value)
        let session = injectedSession ?? SessionManager(authService: authService)
        return AppModel(
            config: validated,
            persistence: persistence,
            authService: authService,
            session: session,
            accountPersistenceLoader: makeTestAccountPersistenceLoader(),
            scopeBuilder: nil
        )
    } catch {
        preconditionFailure("Test persistence must initialize: \(error)")
    }
}

func makeTestAccountPersistenceLoader() -> DefaultAccountPersistenceLoader {
    DefaultAccountPersistenceLoader.forTesting(
        accountsRoot: FileManager.default.temporaryDirectory
            .appending(path: "cf-test-accounts-\(UUID().uuidString)", directoryHint: .isDirectory)
    )
}

func makeTestValidatedConfig() -> ValidatedAppConfig {
    let config = AppConfig(
        apiBaseURL: "https://api.chapterflow.test",
        cognitoRegion: "us-east-1",
        cognitoUserPoolID: "us-east-1_ChapterFlowTests",
        cognitoClientID: "chapterflowtestsclient12345",
        cognitoDomain: "auth.chapterflow.test"
    )

    switch config.validate() {
    case .valid(let validated): return validated
    case .invalid(let issues):
        preconditionFailure("Test configuration must remain valid: \(issues.map(\.code))")
    }
}

@MainActor
func makeTestAppModel(
    session: SessionManager,
    scopeBuilder: @escaping @MainActor (AccountContext) async throws -> SessionScope,
    sessionFeatureModelsBuilder: (@MainActor (SessionScope, AppModel) -> SessionFeatureModels)? = nil,
    captureIdentity: SharedCaptureIdentityStore = SharedCaptureIdentityStore(
        suiteName: "cf-capture-identity-\(UUID().uuidString)"
    )
) -> AppModel {
    let validated = makeTestValidatedConfig()
    do {
        let persistence = try makeTestPersistenceResources()
        let authService = AuthService(config: validated.value)
        let loader = InMemoryAccountPersistenceLoader(
            root: FileManager.default.temporaryDirectory
                .appending(path: "cf-scope-loader-\(UUID().uuidString)")
        )
        return AppModel(
            config: validated,
            persistence: persistence,
            authService: authService,
            session: session,
            accountPersistenceLoader: loader,
            scopeBuilder: scopeBuilder,
            sessionFeatureModelsBuilder: sessionFeatureModelsBuilder ?? makeTestSessionFeatureModels,
            captureIdentity: captureIdentity
        )
    } catch {
        preconditionFailure("Test persistence must initialize: \(error)")
    }
}

@MainActor
func makeTestSessionFeatureModels(
    scope: SessionScope,
    model: AppModel
) -> SessionFeatureModels {
    makeEngagementTestSessionFeatureModels(scope: scope, model: model, engagementClient: MockAPIClient())
}

/// The session owner, with its engagement graph answered by `engagementClient`
/// and publishing into `sharedState` (a hermetic writer, never the device's
/// App Group, unless a test passes `SharedStateWriter.shared` itself).
@MainActor
func makeEngagementTestSessionFeatureModels(
    scope: SessionScope,
    model: AppModel?,
    engagementClient: some APIClientProtocol,
    sharedState: any SharedAppStatePublishing = SharedStateWriter.shared,
    backgroundTasks: any BackgroundTaskAsserting = SystemBackgroundTasks.shared
) -> SessionFeatureModels {
    let stores = SessionPresentationStores.account(
        context: scope.context,
        defaults: UserDefaults(suiteName: "cf-session-models-\(scope.context.instanceID.uuidString)")
    )
    let engagementRepository = EngagementRepository(
        apiClient: engagementClient,
        modelContainer: nil,
        dailyGoalStore: stores.dailyGoalStore,
        sharedState: sharedState,
        workPermit: scope.permit
    )
    let celebrations = CelebrationPresenter()
    return SessionFeatureModels(
        scopeID: scope.context.instanceID,
        notebook: NotebookModel(
            repository: NotebookRepository(
                apiClient: MockAPIClient(),
                accountId: scope.context.accountID
            )
        ),
        reviews: ReviewsModel(
            repository: ReviewsRepository(
                apiClient: MockAPIClient(),
                workPermit: scope.permit
            ),
            workPermit: scope.permit
        ),
        settings: SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: stores.preferences,
            onSignOut: { [weak model] in await model?.signOut() },
            accountContext: scope.context,
            workPermit: scope.permit
        ),
        streak: StreakModel(
            repository: engagementRepository,
            celebrationPresenter: celebrations,
            workPermit: scope.permit,
            celebrationDayStore: stores.keyValueStore
        ),
        celebrations: celebrations,
        dailyGoal: DailyGoalModel(
            repository: engagementRepository,
            store: stores.dailyGoalStore,
            // The same publisher as the repository's, as production composes it.
            sharedState: sharedState,
            workPermit: scope.permit
        ),
        dashboard: DashboardModel(repository: engagementRepository),
        backgroundTasks: backgroundTasks
    )
}

func makeTestPersistenceResources() throws -> AppPersistenceResources {
    let controller = try PersistenceController.makeDefault(storage: .inMemory)
    let fileStore = try FileStore(
        root: FileManager.default.temporaryDirectory
            .appending(path: "cf-app-feature-tests-\(UUID().uuidString)")
    )
    return AppPersistenceResources(
        controller: controller,
        downloadFileStore: fileStore
    )
}

// MARK: - Deployed engagement shapes (W0-ENGAGE02, invariant 18)

/// What the DEPLOYED backend (`ef6f6a7ee`) sends for the engagement routes the
/// session graph drives — copied from the route source, never the canonical
/// `{dashboard:{…}}` / `{streak:{…}}` shapes no deployed server sends.
enum DeployedEngagementWire {
    /// `GET /book/me/streak` — `me/streak/route.ts:29-43`: flat, `lastActiveDate`
    /// (nullable, `_lib/streak-repo.ts:100,131`), `shieldsHeld`, a numeric
    /// `consistencyScore`, no day array.
    static func streak(current: Int, lastActiveDate: String?) -> Data {
        let date = lastActiveDate.map { "\"\($0)\"" } ?? "null"
        let milestone = [7, 14, 30, 60, 100, 365].first { $0 > current }
            .map { #"{"days":\#($0),"ip":50,"daysRemaining":\#($0 - current)}"# } ?? "null"
        return Data(#"""
        {"currentStreak":\#(current),"longestStreak":\#(max(current, 7)),"lastActiveDate":\#(date),
         "shieldsHeld":1,"consistencyScore":40,"nextMilestone":\#(milestone),"milestonesReached":[3]}
        """#.utf8)
    }

    /// `GET /book/me/dashboard` — `me/dashboard/route.ts:131-148`: the web
    /// aggregate, no `dashboard` key; `readingDays` rows per
    /// `_lib/book-metrics-repo.ts:133-159` (`dayKey` UTC `yyyy-MM-dd`).
    static func dashboard(readingDays: [String: Int] = [:]) -> Data {
        let rows = readingDays.keys.sorted().map { key in
            #"{"userId":"u-1","dayKey":"\#(key)","totalActiveMs":\#(readingDays[key] ?? 0),"#
                + #""updatedAt":"\#(key)T14:02:00.000Z","lastActivityAt":"\#(key)T14:02:00.000Z"}"#
        }
        return Data(#"""
        {"catalog":[],"entitlement":{"plan":"FREE"},"profile":null,
         "settings":{"privacy":{"saveReadingHistory":true}},
         "progress":[],"bookStates":[],"chapterStates":[],"saved":[],
         "readingDays":[\#(rows.joined(separator: ","))],
         "badgeAwards":[],"insightPointsBalance":140,"partial":false,"warnings":[]}
        """#.utf8)
    }

    /// `GET /book/me/progress` — `me/progress/route.ts:39-53` (`summary` from
    /// `_lib/progress-repo.ts:458-476`), a reader with no books.
    static let progress = Data(#"""
    {"summary":{"booksStarted":0,"booksCompleted":0,"chaptersCompleted":0,"averageBestScore":0,
     "plan":"FREE","freeBookSlots":2,"unlockedBooksCount":0},"books":[]}
    """#.utf8)

    /// `GET /book/me/reviews?mode=stats` — `me/reviews/route.ts:27-31` +
    /// `_lib/fsrs-repo.ts:290-317`. `dueCards` is the TOTAL.
    static func reviewStats(dueCards: Int) -> Data {
        Data(#"{"stats":{"totalCards":12,"dueCards":\#(dueCards),"avgRetrievability":0.873,"bookIds":["book-a"]}}"#.utf8)
    }

    /// The body the deployed backend sends for `path`, or `nil` for a route
    /// these tests do not serve (the client then sees a 404).
    static func body(forPath path: String, streak: Data) -> Data? {
        if path.hasSuffix("/book/me/streak") { return streak }
        if path.hasSuffix("/book/me/dashboard") { return dashboard() }
        if path.hasSuffix("/book/me/progress") { return progress }
        if path.hasSuffix("/book/me/reviews") { return reviewStats(dueCards: 5) }
        return nil
    }
}

/// Serves ``DeployedEngagementWire`` bodies to the REAL live networking stack,
/// per account: the streak each account's bearer token was registered with.
final class DeployedEngagementURLProtocol: URLProtocol, @unchecked Sendable {
    // `@unchecked`: URLProtocol instances are created and driven by the URL
    // loading system; the only shared state is `streaks`, which is guarded by
    // its own lock.
    private static let streaks = OSAllocatedUnfairLock(initialState: [String: Data]())

    /// The streak body served to requests carrying `Bearer <token>`.
    static func register(bearer token: String, streak: Data) {
        streaks.withLock { $0[token] = streak }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeployedEngagementURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let token = request.value(forHTTPHeaderField: "Authorization")?
            .replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let streak = Self.streaks.withLock { $0[token] }
        let body = streak.flatMap { DeployedEngagementWire.body(forPath: url.path, streak: $0) }
        let response = HTTPURLResponse(
            url: url,
            statusCode: body == nil ? 404 : 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )
        if let response {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: body ?? Data(#"{"error":{"code":"not_found"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
