import AuthKit
import CoreKit
import DesignSystem
import Persistence
import SwiftUI

/// A privacy-safe required-session bootstrap failure.
public struct AppBootstrapSessionFailure: Equatable, Sendable {
    public static let supportCode = "CF-BOOT-SESSION-001"

    public init() {}

    public var supportCode: String { Self.supportCode }
}

/// Closed launch state. Exactly one configured graph is published only after
/// configuration validation, required storage, and required session setup pass.
@MainActor
public enum AppBootstrapState {
    case preparing
    case waitingForProtectedData(AppBootstrapStorageFailure)
    case ready(config: ValidatedAppConfig, model: AppModel)
    case invalidConfiguration(AppConfigurationDiagnosticRecord)
    case storageUnavailable(AppBootstrapStorageFailure)
    case sessionConfigurationFailed(AppBootstrapSessionFailure)
}

@MainActor
protocol AppGraphFactory {
    func makeConfiguredGraph(
        config: ValidatedAppConfig,
        persistence: AppPersistenceResources
    ) throws -> AppModel
}

@MainActor
struct LiveAppGraphFactory: AppGraphFactory {
    /// The account loader the session opens stores with, recording each open
    /// for the account failure screen's consented reset (CL-063).
    var accountStoreRecovery: AccountStoreRecovery?

    func makeConfiguredGraph(
        config: ValidatedAppConfig,
        persistence: AppPersistenceResources
    ) throws -> AppModel {
        // Configure the minimal session boundary before constructing services
        // such as reachability that start process-long observation in init.
        let authService: AuthService
        #if DEBUG
        if AppModel.isHermeticDeferredAuthUITest() {
            // The deferred-auth UI flow must never persist synthetic tokens to
            // Keychain. AuthService and SessionManager share this process-local
            // mirror while retaining the normal signed-out restoration path.
            authService = AuthService(
                config: config.value,
                tokenStore: InMemoryTokenStore()
            )
        } else {
            authService = AuthService(config: config.value)
        }
        #else
        authService = AuthService(config: config.value)
        #endif
        let session = SessionManager(authService: authService)
        // AUTH-02: bind the persistence-owning sign-out wiper (else the retain+warn half is inert).
        session.unsyncedRetentionWiper = Self.makeUnsyncedRetentionWiper(persistence: persistence)
        try session.configure()

        let model = AppModel(
            config: config, persistence: persistence, authService: authService, session: session,
            accountPersistenceLoader: accountStoreRecovery?.loader ?? DefaultAccountPersistenceLoader(),
            scopeBuilder: nil
        )
        model.activateRequiredServices()
        return model
    }

    /// Production sign-out wiper (retain unsynced + warn). Factored out so the
    /// composition seam is testable without booting Amplify.
    static func makeUnsyncedRetentionWiper(persistence: AppPersistenceResources)
    -> @MainActor @Sendable (String) throws -> UnsyncedRetentionWarning? {
        { try UserDataWipe.wipeCacheRetainingUnsyncedWrites(userId: $0, context: persistence.controller.mainContext) }
    }
}

/// Owns the one live bootstrap attempt and prevents stale or duplicate attempts
/// from publishing an application graph.
@Observable
@MainActor
public final class AppBootstrapCoordinator {
    public private(set) var state: AppBootstrapState
    /// The consented reset on offer, only while the app-level store failed to
    /// open or migrate and protected data is available (CL-063).
    private(set) var storeResetFlow: StoreResetFlow?
    /// The account seam `ConfiguredAppRootView` hands to the session screens.
    let accountStoreRecovery: AccountStoreRecovery?

    private let buildConfiguration: AppBuildConfiguration
    private let storeResetter: (any AppStoreResetting)?
    private let diagnostics: any AppConfigurationDiagnosticsRecording
    private let persistenceLoader: any AppPersistenceLoading
    private let graphFactory: any AppGraphFactory
    private let protectedDataAvailability: any ProtectedDataAvailabilityProviding
    private let phaseRecorder: any AppBootstrapPhaseRecording
    private let validatedConfig: ValidatedAppConfig?
    private var attempt: Task<Void, Never>?
    private var protectedDataWait: Task<Void, Never>?
    private var attemptGeneration: UInt = 0
    private var didRecordFirstLaunchView = false

    public convenience init(
        config: AppConfig,
        buildConfiguration: AppBuildConfiguration
    ) {
        let loader = DefaultAppPersistenceLoader()
        let accountStoreRecovery = AccountStoreRecovery.live()
        self.init(
            config: config,
            buildConfiguration: buildConfiguration,
            diagnostics: NoopAppConfigurationDiagnosticsRecorder(),
            persistenceLoader: loader,
            graphFactory: LiveAppGraphFactory(accountStoreRecovery: accountStoreRecovery),
            protectedDataAvailability: SystemProtectedDataAvailabilityProvider(),
            phaseRecorder: SignpostAppBootstrapPhaseRecorder(),
            storeResetter: loader,
            accountStoreRecovery: accountStoreRecovery
        )
    }

    init(
        config: AppConfig,
        buildConfiguration: AppBuildConfiguration,
        diagnostics: any AppConfigurationDiagnosticsRecording,
        persistenceLoader: any AppPersistenceLoading,
        graphFactory: any AppGraphFactory,
        protectedDataAvailability: any ProtectedDataAvailabilityProviding = SystemProtectedDataAvailabilityProvider(),
        phaseRecorder: any AppBootstrapPhaseRecording = NoopAppBootstrapPhaseRecorder(),
        storeResetter: (any AppStoreResetting)? = nil,
        accountStoreRecovery: AccountStoreRecovery? = nil
    ) {
        self.storeResetter = storeResetter
        self.accountStoreRecovery = accountStoreRecovery
        self.buildConfiguration = buildConfiguration
        self.diagnostics = diagnostics
        self.persistenceLoader = persistenceLoader
        self.graphFactory = graphFactory
        self.protectedDataAvailability = protectedDataAvailability
        self.phaseRecorder = phaseRecorder
        _ = try? phaseRecorder.record(.bootstrapStarted)

        switch config.validate() {
        case .valid(let validated):
            validatedConfig = validated
            state = .preparing

        case .invalid(let issues):
            validatedConfig = nil
            let record = AppConfigurationDiagnosticRecord(
                status: .invalid,
                buildConfiguration: buildConfiguration,
                issues: issues,
                liveServicesConstructed: false
            )
            _ = try? diagnostics.record(record)
            state = .invalidConfiguration(record)
        }

        if case .invalidConfiguration = state {
            recordPhase(.invalidConfigurationFailed)
        }
    }

    isolated deinit {
        attempt?.cancel()
        protectedDataWait?.cancel()
    }

    /// Records the first available launch surface once, independently of which
    /// closed bootstrap state owns that frame.
    func markFirstLaunchViewAvailable() {
        guard !didRecordFirstLaunchView else { return }
        didRecordFirstLaunchView = true
        recordPhase(.firstLaunchViewAvailable)
    }

    /// Starts the initial attempt. Repeated starts while preparing, ready, or in
    /// a terminal state never create another task or graph.
    public func start() {
        guard case .preparing = state, attempt == nil else { return }
        beginAttempt()
    }

    /// Retries only recoverable bootstrap failures. The state changes to
    /// preparing synchronously so repeated taps cannot overlap attempts.
    public func retry() {
        switch state {
        case .storageUnavailable(let failure) where failure.isRetryMeaningful:
            storeResetFlow = nil
            state = .preparing
            beginAttempt()
        case .sessionConfigurationFailed:
            state = .preparing
            beginAttempt()
        case .preparing, .waitingForProtectedData, .ready,
             .invalidConfiguration, .storageUnavailable:
            break
        }
    }

    /// Cancels the owned attempt when the launch root leaves the hierarchy.
    public func cancel() {
        guard attempt != nil || protectedDataWait != nil else { return }
        attemptGeneration &+= 1
        attempt?.cancel()
        protectedDataWait?.cancel()
        attempt = nil
        protectedDataWait = nil
        if case .waitingForProtectedData = state {
            state = .preparing
        }
    }

    /// Awaitable test/view-lifetime hook for the currently owned attempt.
    func waitForCurrentAttempt() async {
        await attempt?.value
    }

    /// Atomically supersedes an active attempt. Generation checks guarantee a
    /// loader that ignores cancellation still cannot publish stale results.
    func restartActiveAttempt() {
        guard validatedConfig != nil else { return }
        state = .preparing
        beginAttempt(replacingCurrent: true)
    }

    private func beginAttempt(replacingCurrent: Bool = false) {
        guard let validatedConfig else { return }
        if replacingCurrent {
            attempt?.cancel()
            protectedDataWait?.cancel()
            attempt = nil
            protectedDataWait = nil
        } else {
            guard attempt == nil, protectedDataWait == nil else { return }
        }

        attemptGeneration &+= 1
        let generation = attemptGeneration
        guard protectedDataAvailability.isAvailable else {
            waitForProtectedData(generation: generation)
            return
        }

        state = .preparing
        recordPhase(.persistenceOpenStarted)
        let loader = persistenceLoader
        attempt = Task { @MainActor [weak self, loader] in
            do {
                let persistence = try await loader.load()
                try Task.checkCancellation()
                self?.finishStorageLoad(
                    persistence,
                    config: validatedConfig,
                    generation: generation
                )
            } catch let failure as AppPersistenceLoadFailure {
                self?.finishStorageFailure(failure, generation: generation)
            } catch is CancellationError {
                if Task.isCancelled {
                    self?.finishCancellation(generation: generation)
                } else {
                    self?.finishStorageFailure(nil, generation: generation)
                }
            } catch {
                self?.finishStorageFailure(nil, generation: generation)
            }
        }
    }

    private func finishStorageLoad(
        _ persistence: AppPersistenceResources,
        config: ValidatedAppConfig,
        generation: UInt
    ) {
        guard generation == attemptGeneration else { return }
        recordPhase(.persistenceOpenCompleted)
        recordPhase(.requiredSessionSetupStarted)

        do {
            let model = try graphFactory.makeConfiguredGraph(
                config: config,
                persistence: persistence
            )
            let record = AppConfigurationDiagnosticRecord(
                status: .valid,
                buildConfiguration: buildConfiguration,
                issues: [],
                liveServicesConstructed: true
            )
            _ = try? diagnostics.record(record)
            recordPhase(.requiredSessionSetupCompleted)
            attempt = nil
            state = .ready(config: config, model: model)
            recordPhase(.readyPublished)
        } catch {
            attempt = nil
            state = .sessionConfigurationFailed(AppBootstrapSessionFailure())
            recordPhase(.requiredSessionSetupFailed)
        }
    }

    private func finishStorageFailure(
        _ failure: AppPersistenceLoadFailure?,
        generation: UInt
    ) {
        guard generation == attemptGeneration else { return }

        if !protectedDataAvailability.isAvailable {
            attempt = nil
            waitForProtectedData(generation: generation)
            return
        }

        let category: AppBootstrapStorageFailureCategory
        let phase: AppBootstrapPhase
        switch failure {
        case .persistentStoreOpenOrMigration:
            category = .persistentStoreOpenOrMigration
            phase = .persistentStoreOpenOrMigrationFailed
        case .requiredFileStore:
            category = .requiredFileStore
            phase = .requiredFileStoreFailed
        case nil:
            category = .unavailable
            phase = .storageUnavailableFailed
        }
        attempt = nil
        state = .storageUnavailable(AppBootstrapStorageFailure(category: category))
        storeResetFlow = category == .persistentStoreOpenOrMigration ? makeStoreResetFlow() : nil
        recordPhase(phase)
    }

    /// A reset flow for the app-level store. Measuring reads a copy; only the
    /// confirmation deletes, and success starts one fresh attempt. The reset
    /// logs its own fixed-name, count-only events (`StoreRecoveryManager`).
    private func makeStoreResetFlow() -> StoreResetFlow? {
        guard let storeResetter, protectedDataAvailability.isAvailable else { return nil }
        return StoreResetFlow(
            measure: { try await storeResetter.measureStoreSalvage() },
            reset: { try await storeResetter.resetStore(keeping: $0) },
            onReset: { [weak self] in self?.retry() }
        )
    }

    private func finishCancellation(generation: UInt) {
        guard generation == attemptGeneration else { return }
        attempt = nil
    }

    private func waitForProtectedData(generation: UInt) {
        guard generation == attemptGeneration, protectedDataWait == nil else { return }
        state = .waitingForProtectedData(
            AppBootstrapStorageFailure(category: .protectedDataUnavailable)
        )
        recordPhase(.protectedDataWaiting)

        let availability = protectedDataAvailability
        protectedDataWait = Task { @MainActor [weak self, availability] in
            await availability.waitUntilAvailable()
            guard !Task.isCancelled else { return }
            self?.protectedDataBecameAvailable(generation: generation)
        }
    }

    private func protectedDataBecameAvailable(generation: UInt) {
        guard generation == attemptGeneration,
              case .waitingForProtectedData = state,
              protectedDataAvailability.isAvailable else { return }
        protectedDataWait = nil
        state = .preparing
        recordPhase(.protectedDataBecameAvailable)
        beginAttempt()
    }

    private func recordPhase(_ phase: AppBootstrapPhase) {
        _ = try? phaseRecorder.record(phase)
    }
}

/// Root switch between a lightweight first frame, one configured application
/// graph, and dedicated actionable failure surfaces.
public struct ConfiguredAppRootView: View {
    private let bootstrap: AppBootstrapCoordinator

    public init(bootstrap: AppBootstrapCoordinator) {
        self.bootstrap = bootstrap
    }

    public var body: some View {
        ZStack {
            switch bootstrap.state {
            case .preparing:
                BootstrapPreparingView()

            case .waitingForProtectedData(let failure):
                ProtectedDataWaitingView(supportCode: failure.supportCode.rawValue)

            case .ready(let validated, let model):
                AppRootView(model: model).analyticsConsentPrompt(model).appAppearance().remoteKillSwitches(model.appConfigService).exportLeftoverSweep()
                    .environment(\.appConfig, validated.value)
                    .environment(\.accountStoreRecovery, bootstrap.accountStoreRecovery)

            case .invalidConfiguration(let diagnostic):
                InvalidDevelopmentConfigurationView(diagnostic: diagnostic)

            case .storageUnavailable(let failure):
                BootstrapFailureView(
                    kind: .storage,
                    supportCode: failure.supportCode.rawValue,
                    onRetry: bootstrap.retry,
                    resetFlow: bootstrap.storeResetFlow
                )

            case .sessionConfigurationFailed(let failure):
                BootstrapFailureView(
                    kind: .session,
                    supportCode: failure.supportCode,
                    onRetry: bootstrap.retry
                )
            }
        }
        .task {
            bootstrap.markFirstLaunchViewAvailable()
            bootstrap.start()
            await bootstrap.waitForCurrentAttempt()
        }
        .onDisappear { bootstrap.cancel() }
    }
}
