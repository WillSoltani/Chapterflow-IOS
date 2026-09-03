import AuthKit
import CoreKit
import EngagementFeature
import Foundation
import Networking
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
            session: session
        )
    } catch {
        preconditionFailure("Test persistence must initialize: \(error)")
    }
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
    let stores = SessionPresentationStores.account(
        context: scope.context,
        defaults: UserDefaults(suiteName: "cf-session-models-\(scope.context.instanceID.uuidString)")
    )
    let engagementRepository = EngagementRepository(
        apiClient: MockAPIClient(),
        modelContainer: nil,
        // This fixture's scope has no account container, so it publishes no App
        // Group snapshot — which is what a graph with no account-scoped goal
        // store must do.
        dailyGoalStore: stores.dailyGoalStore,
        workPermit: scope.permit
    )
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
            celebrationPresenter: CelebrationPresenter(),
            workPermit: scope.permit
        ),
        dailyGoal: DailyGoalModel(
            repository: engagementRepository,
            store: stores.dailyGoalStore
        ),
        dashboard: DashboardModel(repository: engagementRepository),
        celebrations: CelebrationPresenter()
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
