import AuthKit
import CoreKit
import Foundation
import LibraryFeature
import Models
import Networking
import Persistence

/// Guest / no-active-scope repositories and stores.
///
/// Public catalog only; the guest presentation stores use a dedicated public
/// namespace and never fall back to a prior account's private keys.
@MainActor
struct GuestRepositories {
    let libraryRepository: any LibraryRepository
    let bookDetailRepository: any BookDetailRepository
    let presentationStores: SessionPresentationStores
    let workPermit: SessionWorkPermit
    let analytics: any AnalyticsClient
}

/// Process-long platform services that only exist on iOS (MetricKit crash
/// diagnostics and the background-task coordinator). On other hosts this is an
/// empty value so the environment shape stays uniform.
#if os(iOS)
@MainActor
struct AppPlatformServices {
    let metricKitSubscriber: MetricKitCrashSubscriber
    let backgroundSyncCoordinator: BackgroundSyncCoordinator
}
#else
@MainActor
struct AppPlatformServices {}
#endif

/// The immutable process-scope dependency container created once at app start.
///
/// WP-ARCH-02b: this is the composition root. Aggregating the feature-package
/// repositories/services is precisely its job, so it may import many packages —
/// but it holds only immutable `let` references, declares no `@Observable`
/// state, and exposes no behavior beyond `init` and pure factory helpers. All
/// mutable session state lives in `SessionCoordinator`; all navigation state
/// lives in `AppRouter`.
@MainActor
final class AppEnvironment {

    // MARK: - Configuration & identity

    let validatedConfig: ValidatedAppConfig
    let authService: AuthService
    let session: SessionManager

    // MARK: - Process-long services

    let crashReporter: any CrashReporter
    let reachability: ReachabilityService
    let appConfigService: AppConfigService
    let reviewPromptController: ReviewPromptController
    let apiObservationHealthRecorder: APIObservationHealthRecorder
    let spotlightIndexer: SpotlightIndexer

    // MARK: - Guest / no-active-scope graph

    let guest: GuestRepositories

    // MARK: - Session-scope construction inputs

    let accountPersistenceLoader: any AccountPersistenceLoading
    let backgroundWorkBroker: SessionBackgroundWorkBroker

    /// Builds one authenticated account scope. Injected in tests; the production
    /// default wires the live `DefaultSessionScopeFactory`.
    let scopeBuilder: @MainActor (AccountContext) async throws -> SessionScope

    // MARK: - Platform services

    let platform: AppPlatformServices

    /// The resolved app configuration value.
    var config: AppConfig { validatedConfig.value }

    // MARK: - Init

    init(
        config validatedConfig: ValidatedAppConfig,
        persistence: AppPersistenceResources,
        authService: AuthService,
        session: SessionManager,
        accountPersistenceLoader: any AccountPersistenceLoading,
        scopeBuilder injectedScopeBuilder: (@MainActor (AccountContext) async throws -> SessionScope)?
    ) {
        let config = validatedConfig.value
        self.validatedConfig = validatedConfig
        self.authService = authService
        self.session = session
        self.accountPersistenceLoader = accountPersistenceLoader

        let reporter = CrashReporterFactory.make(
            dsn: config.sentryDSN,
            environment: {
                #if DEBUG
                return "development"
                #else
                return "production"
                #endif
            }()
        )
        crashReporter = reporter

        let observationComposition = LiveAPIClientComposition(
            config: config,
            tokenProvider: session,
            reporter: reporter,
            initialSessionState: Self.apiObservationSessionState(for: session.authState),
            signOutPurgeSource: session
        )
        let client = observationComposition.client
        apiObservationHealthRecorder = observationComposition.healthRecorder
        appConfigService = AppConfigService(apiClient: client)

        let reachability = ReachabilityService()
        self.reachability = reachability

        let publicRepository = LiveLibraryRepository(
            client: client,
            container: persistence.controller.container,
            reachability: reachability
        )
        guest = GuestRepositories(
            libraryRepository: GuestPublicLibraryRepository(base: publicRepository),
            bookDetailRepository: GuestPublicBookDetailRepository(
                base: LiveBookDetailRepository(client: client)
            ),
            presentationStores: SessionPresentationStores.guest(),
            workPermit: SessionWorkPermit(),
            analytics: NoopAnalyticsClient()
        )

        reviewPromptController = ReviewPromptController(
            store: KeyValueReviewPromptVersionStore(),
            currentVersion: Bundle.main.appShortVersion
        )
        spotlightIndexer = SpotlightIndexer()

        let broker = SessionBackgroundWorkBroker()
        backgroundWorkBroker = broker
        let factory = DefaultSessionScopeFactory(
            config: validatedConfig,
            apiClientFactory: observationComposition.clientFactory,
            session: session,
            persistenceLoader: accountPersistenceLoader,
            reachability: reachability,
            backgroundBroker: broker
        )
        scopeBuilder = injectedScopeBuilder ?? { context in
            try await factory.make(context: context)
        }

        #if os(iOS)
        platform = AppPlatformServices(
            metricKitSubscriber: MetricKitCrashSubscriber(
                reporter: reporter,
                analytics: NoopAnalyticsClient()
            ),
            backgroundSyncCoordinator: AppModel.makeCoordinator(broker: broker)
        )
        #else
        platform = AppPlatformServices()
        #endif
    }

    // MARK: - Pure factory helpers

    /// Maps an auth state to the API observer's coarse session state.
    static func apiObservationSessionState(
        for authState: AuthState
    ) -> APIObservationSessionState {
        if case .signedIn = authState {
            .signedIn
        } else {
            .signedOut
        }
    }
}
