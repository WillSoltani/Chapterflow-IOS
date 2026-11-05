import AIFeature
import AuthKit
import CoreKit
import EngagementFeature
import Foundation
import LibraryFeature
import Networking
import NotificationsFeature
import OnboardingFeature
import PaywallFeature
import Persistence
import QuizFeature
import ReaderFeature
import SettingsFeature
import SocialFeature
import SyncEngine

enum SessionScopeState: Sendable, Equatable {
    case constructed
    case active
    case quiesced
    case invalidated
}

enum SessionScopePhase: Sendable, Equatable {
    case none
    case preparing
    case active
    case failure
    case quiescing
}

struct SessionScopeOperations: Sendable {
    let activate: @MainActor @Sendable () async -> Void
    let quiesce: @MainActor @Sendable () async -> Void
    let resume: @MainActor @Sendable () async -> Void
    let invalidate: @MainActor @Sendable () async -> Void

    static let inert = SessionScopeOperations(
        activate: {},
        quiesce: {},
        resume: {},
        invalidate: {}
    )
}

/// The single lifetime owner for one authenticated account graph.
@MainActor
final class SessionScope {
    let context: AccountContext
    let permit: SessionWorkPermit
    let graph: SessionPrivateGraph?
    private let operations: SessionScopeOperations
    private(set) var state: SessionScopeState = .constructed

    init(
        context: AccountContext,
        permit: SessionWorkPermit = SessionWorkPermit(),
        graph: SessionPrivateGraph? = nil,
        operations: SessionScopeOperations = .inert
    ) {
        self.context = context
        self.permit = permit
        self.graph = graph
        self.operations = operations
    }

    func activate() async {
        guard state == .constructed else { return }
        await operations.activate()
        guard state == .constructed else { return }
        state = .active
    }

    func quiesce() async {
        guard state == .active else { return }
        state = .quiesced
        permit.quiesce()
        await operations.quiesce()
    }

    func resume() async {
        guard state == .quiesced else { return }
        permit.resume()
        await operations.resume()
        guard state == .quiesced else { return }
        state = .active
    }

    func invalidate() async {
        guard state != .invalidated else { return }
        state = .invalidated
        permit.invalidate()
        await operations.invalidate()
    }
}

struct SessionBackgroundWork: Sendable {
    let scopeID: UUID
    let refresh: @Sendable () async -> Void
    let processing: @Sendable () async -> Void
}

actor SessionBackgroundWorkBroker {
    private var work: SessionBackgroundWork?

    func install(_ work: SessionBackgroundWork) {
        self.work = work
    }

    func remove(scopeID: UUID) {
        guard work?.scopeID == scopeID else { return }
        work = nil
    }

    func runRefresh() async {
        guard let work else { return }
        await work.refresh()
    }

    func runProcessing() async {
        guard let work else { return }
        await work.processing()
    }

    var hasActiveScope: Bool { work != nil }
}

@MainActor
final class SessionPrivateGraph {
    let context: AccountContext
    let apiClient: any APIClientProtocol
    let persistence: AccountPersistenceResources
    let libraryRepository: any LibraryRepository
    /// The same live repository as ``libraryRepository``, under the narrower
    /// contract the widget-cover producer needs: read the cached catalog and
    /// NOTHING else — no fetch, no revalidation (WP-COVER-03).
    let widgetCoverCatalog: any CachedCoverCatalog
    let bookDetailRepository: any BookDetailRepository
    let socialRepository: any SocialRepository
    let aiRepository: any AIRepository
    let readerRepository: any ReaderRepository
    let quizRepository: any QuizRepository
    let annotationRepository: any AnnotationRepository
    let reviewsRepository: ReviewsRepository
    let notebookRepository: NotebookRepository
    let captureAccountSync: CaptureAccountSync
    /// The account's engagement read path — dashboard, streak, progress, badges,
    /// flow points, tier — and, through `fetchDashboardSnapshot`, the ONLY
    /// producer of the App Group snapshot the home-screen widgets and the streak
    /// Live Activity read. Built here so its durable `CachedKeyValue` cache is
    /// this account's container, its transport is this session's client, and its
    /// goal store is this account's, never the process-global one.
    let engagementRepository: EngagementRepository
    let keyValueStore: KeyValueStore
    let preferences: AppPreferences
    let dailyGoalStore: DailyGoalStore
    let audioPlayerModel: AudioPlayerModel
    let onboardingRepository: any OnboardingRepository
    let settingsRepository: any SettingsRepository
    let storeKitService: StoreKitService
    let entitlementService: EntitlementService
    let apnsManager: APNSRegistrationManager
    let notificationSettingsModel: NotificationSettingsModel
    let notificationInboxModel: NotificationInboxModel
    let syncEngine: SyncEngine
    let downloadManager: DownloadManager
    let analytics: DefaultAnalyticsClient
    /// Account-scoped analytics-consent service (CF-029 / PRIV-02). Owns the
    /// persisted consent decision and drives `analytics.setConsent`; handed to
    /// `SettingsModel` so the Privacy toggle reaches the live facade (WP-WIRE-02).
    let privacyService: PrivacySettingsService

    let permit: SessionWorkPermit
    private let teardownPermit: SessionWorkPermit
    private let backgroundBroker: SessionBackgroundWorkBroker
    private var wasAudioPlaying = false

    static func storeKitAccountBinding(
        for context: AccountContext
    ) -> StoreKitAccountBinding? {
        StoreKitAccountBinding(accountID: context.accountID)
    }

    // This is the composition root for the complete private graph; keeping the
    // construction in one initializer makes partial account graphs impossible.
    // swiftlint:disable:next function_body_length
    init(
        context: AccountContext,
        permit: SessionWorkPermit,
        apiClientFactory: LiveAPIClientFactory,
        session: SessionManager,
        persistence: AccountPersistenceResources,
        config: AppConfig,
        reachability: ReachabilityService,
        backgroundBroker: SessionBackgroundWorkBroker
    ) throws {
        precondition(persistence.matches(storageNamespace: context.storageNamespace))
        self.context = context
        self.permit = permit
        self.persistence = persistence
        self.backgroundBroker = backgroundBroker
        let teardownPermit = SessionWorkPermit(initialState: .quiesced)
        self.teardownPermit = teardownPermit

        let accountTokenProvider = AccountBoundSessionTokenProvider(
            context: context,
            session: session,
            permit: permit
        )
        let baseAPIClient = apiClientFactory.make(tokenProvider: accountTokenProvider)
        let client = SessionScopedAPIClient(
            base: baseAPIClient,
            context: context,
            session: session,
            permit: permit
        )
        apiClient = client
        let container = persistence.controller.container
        let syncEngine = SyncEngine(apiClient: client, container: container)
        self.syncEngine = syncEngine
        let presentationStores = SessionPresentationStores.account(context: context)
        let keyValueStore = presentationStores.keyValueStore
        let preferences = presentationStores.preferences
        self.keyValueStore = keyValueStore
        self.preferences = preferences
        dailyGoalStore = presentationStores.dailyGoalStore

        let liveLibraryRepository = LiveLibraryRepository(
            client: client,
            container: container,
            reachability: reachability
        )
        libraryRepository = liveLibraryRepository
        // One repository, two contracts — not a second catalog cache.
        widgetCoverCatalog = liveLibraryRepository
        bookDetailRepository = LiveBookDetailRepository(client: client)
        socialRepository = try LiveSocialRepository(
            client: client,
            storageNamespace: context.storageNamespace,
            workPermit: permit,
            // Blocks and reports are durable user work: they are journaled into
            // the shared mutation outbox and their server answers are read back
            // from the outcome ledger, so a block still holds after a kill and a
            // report is never called received before the server says it is.
            container: container,
            accountID: context.accountID
        )
        aiRepository = LiveAIRepository(client: client, accountID: context.accountID, consentNamespace: context.storageNamespace, historyContainer: container)
        readerRepository = LiveReaderRepository(
            client: client,
            store: keyValueStore,
            container: container,
            reachability: reachability,
            accountID: context.accountID,
            workPermit: permit
        )
        quizRepository = LiveQuizRepository(
            client: client,
            container: container,
            reachability: reachability,
            accountID: context.accountID,
            workPermit: permit
        )
        annotationRepository = LiveAnnotationRepository(
            container: container,
            accountID: context.accountID,
            triggerSync: { [syncEngine, accountID = context.accountID] in
                await syncEngine.triggerDrain(userId: accountID)
            },
            workPermit: permit
        )
        reviewsRepository = ReviewsRepository(
            apiClient: client,
            modelContainer: container,
            accountID: context.accountID,
            workPermit: permit,
            // Review grades are journaled by the repository and dispatched ONLY
            // here. `PendingMutation` has one drainer; a second one in the
            // feature would race this engine and apply a grade twice.
            dispatchGrades: { [syncEngine, accountID = context.accountID] in
                await syncEngine.drainPendingWork(userId: accountID)
            },
            // Offline, a grade is journaled and nothing is handed off: a drain
            // pass spends one of the engine's eight terminal attempts on every
            // queued row for this account, and quarantine has no way back.
            isConnected: { [reachability] in reachability.isConnectedSync }
        )
        notebookRepository = NotebookRepository(
            apiClient: client, accountId: context.accountID, modelContainer: container,
            outbox: .syncEngine(syncEngine, accountID: context.accountID), workPermit: permit,
            isConnected: { [reachability] in reachability.isConnectedSync }
        )
        captureAccountSync = CaptureAccountSync(context: context, container: container, permit: permit, syncEngine: syncEngine)
        engagementRepository = EngagementRepository(
            apiClient: client,
            modelContainer: container,
            // The identity half. `publishSharedState` reads the goal from THIS
            // store; handing it the process-global `DailyGoalStore.shared`
            // would publish one account's goal into another account's App Group
            // snapshot (the WP-ID-01A defect class).
            dailyGoalStore: presentationStores.dailyGoalStore,
            // One writer per process — the same one the erase seal covers.
            sharedState: SharedStateWriter.shared,
            // The lifetime half. A snapshot resolved from cache after this
            // session ends publishes nothing.
            workPermit: permit
        )
        onboardingRepository = LiveOnboardingRepository(apiClient: client)
        settingsRepository = LiveSettingsRepository(client: client)

        // The store and account identity are what make measured listening
        // DURABLE (WP-AUDIO-02): an increment the server has not accepted is
        // written to this account's SYNC-03 outbox and replayed by
        // `MutationKind.listeningSession`. Without them every enqueue answers
        // `false` and listening the server refused records zero minutes.
        //
        // `downloadedPlans` is the read-only window onto this account's
        // downloads (WP-AUDIO-OFFLINE-01). Without it every chapter is fetched
        // over the network, so a downloaded book cannot be listened to out of
        // range; with it the player never asks the network for a chapter whose
        // audio is already on the device. The store holds only the account's
        // download file store and can write nothing through it — the manager
        // built here remains the single owner of what is on disk, and is
        // ASKED, never bypassed, for the one thing the files cannot answer:
        // whether a book with no plan record is downloaded at all.
        let downloadManager = DownloadManager(
            resources: persistence,
            apiClient: client,
            preferences: preferences,
            workPermit: permit
        )
        self.downloadManager = downloadManager
        let audioPlayer = AudioPlayer(
            repository: LiveAudioRepository(
                client: client,
                container: container,
                accountID: context.accountID
            ),
            downloadedPlans: DownloadedAudioPlanStore(
                fileStore: persistence.downloadFileStore,
                // Unreadable counts as "could hold" (CL-089): never "download it".
                holdsDownload: { [downloadManager, accountID = context.accountID] bookId in
                    await downloadManager.couldHoldDownload(bookId: bookId, userId: accountID)
                }
            )
        )

        // Built before the player so the player's single "offer Listen"
        // predicate (invariant 12) can read the server-confirmed entitlement.
        let storeKitService = StoreKitService(
            apiClient: client,
            config: StoreKitConfig.from(config),
            accountBinding: Self.storeKitAccountBinding(for: context)
        )
        self.storeKitService = storeKitService
        let entitlementService = EntitlementService(
            storeKitService: storeKitService,
            apiClient: client,
            storeKitConfig: StoreKitConfig.from(config),
            store: keyValueStore
        )
        self.entitlementService = entitlementService
        // No audio session is touched here (CL-020): the model takes it on the
        // first accepted play. Listen is offered only to a server-confirmed Pro
        // account — `isPro` is false until the backend says otherwise — while
        // the served `audio_narration` kill switch is not false (OD-19).
        audioPlayerModel = AudioPlayerModel(
            player: audioPlayer,
            preferences: preferences,
            offersListen: { [weak entitlementService] in RemoteKillSwitches.offersListen(isPro: entitlementService?.isPro ?? false, flags: RemoteKillSwitches.current) }
        )

        #if os(iOS)
        let authorizer: any NotificationAuthorizerProtocol = NotificationAuthorizer()
        #else
        let authorizer: any NotificationAuthorizerProtocol = SessionHostNotificationAuthorizer()
        #endif
        let teardownTokenProvider = AccountBoundSessionTokenProvider(
            context: context,
            session: session,
            permit: teardownPermit
        )
        let teardownBaseAPIClient = apiClientFactory.make(
            tokenProvider: teardownTokenProvider
        )
        let teardownClient = SessionScopedAPIClient(
            base: teardownBaseAPIClient,
            context: context,
            session: session,
            permit: teardownPermit
        )
        let registrationRepository = LiveDeviceRegistrationRepository(apiClient: teardownClient)
        apnsManager = APNSRegistrationManager(
            authorizer: authorizer,
            repository: registrationRepository,
            storageNamespace: context.storageNamespace
        )
        notificationSettingsModel = NotificationSettingsModel(
            repository: LiveNotificationPreferencesRepository(apiClient: client),
            authorizer: authorizer,
            pendingStore: keyValueStore
        )
        notificationInboxModel = NotificationInboxModel(
            repository: LiveNotificationInboxRepository(
                apiClient: client, storageNamespace: context.storageNamespace, workPermit: permit
            ),
            badgeSink: AppIconBadge.system
        )

        let analyticsBaseURL = URL(string: config.apiBaseURL)
            ?? URL(string: "https://invalid.chapterflow.invalid")!
        let analyticsTokenProvider = AccountBoundSessionTokenProvider(
            context: context,
            session: session,
            permit: permit
        )
        let analyticsTransport = URLSessionAnalyticsTransport(
            baseURL: analyticsBaseURL,
            tokenProvider: { [analyticsTokenProvider] in
                try? await analyticsTokenProvider.validToken()
            }
        )
        // Hydrate the live facade from the account's PERSISTED consent (PRIV-02):
        // a returning reader who opted in starts collecting, everyone else stays
        // deny-by-default. The same store backs the Settings toggle below, so the
        // hydration read and later writes can never disagree (WP-WIRE-02).
        let consentStore = UserDefaultsAnalyticsConsentStore()
        let analyticsWiring = try AccountAnalyticsComposition.make(
            storageNamespace: context.storageNamespace,
            store: consentStore,
            makeClient: { consent in
                try DefaultAnalyticsClient.makeDurable(
                    transport: analyticsTransport,
                    consent: consent,
                    storageNamespace: context.storageNamespace,
                    workPermit: permit
                )
            }
        )
        analytics = analyticsWiring.analytics
        privacyService = analyticsWiring.privacyService
    }

    func activate() async {
        // WP-COVER-03: where the home-screen widget's cover comes from. The
        // producer reads THIS session's cached catalog and the cover cache the
        // shelves fill — two caches, no network — so it is this session's, and
        // it is attached here, awaited, before `SessionCoordinator` installs
        // the feature models that lift the seal a previous account's deletion
        // left. This session's first card already has somewhere to get a cover.
        await SharedStateWriter.shared.configure(
            coverProducer: WidgetCoverProducer.production(catalog: widgetCoverCatalog),
            owner: context.instanceID
        )
        // APNs uses the teardown-bound client for both normal registration and
        // sign-out unregistration. Keep that permit active for the lifetime of
        // the scope, then quiesce it only after sign-out work completes.
        await teardownPermit.resume()
        entitlementService.start()
        apnsManager.start()
        // Background-session events, the held book, the storage cap (CL-023/088/087).
        await downloadManager.activateForSession(userId: context.accountID) { [weak player = audioPlayerModel] in
            player?.plan.map { [$0.bookId] } ?? []
        }
        await syncEngine.start(userId: context.accountID)
        await backgroundBroker.install(backgroundWork)
        await analytics.flush()
    }

    func quiesce() async {
        await teardownPermit.resume()
        await entitlementService.pause()
        await downloadManager.pause()
        wasAudioPlaying = await audioPlayerModel.pauseForSessionBoundary()
        _ = await apnsManager.handleSignOut()
        await notificationSettingsModel.cancelAndReset()
        notificationInboxModel.cancelAndReset()
        await reviewsRepository.invalidate()
        await analytics.suspendForSessionBoundary()
        await syncEngine.stop()
        await backgroundBroker.remove(scopeID: context.instanceID)
        await teardownPermit.quiesce()
    }

    func resume() async {
        await teardownPermit.resume()
        await entitlementService.resume()
        await downloadManager.resume()
        await analytics.resumeAfterSessionBoundary()
        apnsManager.resume()
        await syncEngine.start(userId: context.accountID)
        await backgroundBroker.install(backgroundWork)
        await audioPlayerModel.resumeAfterSessionBoundary(
            shouldResumePlayback: wasAudioPlaying
        )
        wasAudioPlaying = false
    }

    func invalidate() async {
        // The cover producer holds this session's repository, and through it
        // this account's container and client. Left attached to the
        // process-wide writer it would answer after the scope was torn down —
        // a signed-out account's store read on the next account's behalf
        // (AGENTS §9) — so the session that attached it takes it away, the same
        // shape as the capture fingerprint cleared at sign-out. Keyed by owner:
        // a scope ending after the NEXT one attached detaches nothing.
        await SharedStateWriter.shared.configure(coverProducer: nil, owner: context.instanceID)
        await teardownPermit.invalidate()
        await backgroundBroker.remove(scopeID: context.instanceID)
        await entitlementService.stop()
        await downloadManager.invalidate()
        apnsManager.stopAndReset()
        await notificationSettingsModel.cancelAndReset()
        notificationInboxModel.cancelAndReset()
        await syncEngine.stop()
        await audioPlayerModel.stopForSessionBoundary()
        #if os(iOS)
        // Review scheduling is disabled until it has account-scoped ownership.
        // Remove any legacy pending or delivered A presentation only at
        // irreversible teardown so a failed sign-out can resume the exact A
        // scope without losing state during the reversible phase.
        await ReviewNotificationScheduler.shared.cancelAll()
        #endif
        await analytics.suspendForSessionBoundary()
    }

    private var backgroundWork: SessionBackgroundWork {
        let accountID = context.accountID
        let scopeID = context.instanceID
        let syncEngine = syncEngine
        let entitlementService = entitlementService
        let downloadManager = downloadManager
        return SessionBackgroundWork(
            scopeID: scopeID,
            refresh: {
                await syncEngine.drainAndWait(userId: accountID)
                guard !Task.isCancelled else { return }
                await entitlementService.refresh()
            },
            processing: {
                await downloadManager.resumeInterruptedDownloads(userId: accountID)
                guard !Task.isCancelled else { return }
                await downloadManager.prefetchNextChapters(userId: accountID)
            }
        )
    }
}

struct DefaultSessionScopeFactory {
    let config: ValidatedAppConfig
    let apiClientFactory: LiveAPIClientFactory
    let session: SessionManager
    let persistenceLoader: any AccountPersistenceLoading
    let reachability: ReachabilityService
    let backgroundBroker: SessionBackgroundWorkBroker

    @MainActor
    func make(context: AccountContext) async throws -> SessionScope {
        try Task.checkCancellation()
        let persistence = try await persistenceLoader.load(
            storageNamespace: context.storageNamespace
        )
        try Task.checkCancellation()
        guard persistence.matches(storageNamespace: context.storageNamespace) else {
            throw AccountPersistenceLoadFailure.invalidStorageNamespace
        }
        let permit = SessionWorkPermit()
        let graph = try SessionPrivateGraph(
            context: context,
            permit: permit,
            apiClientFactory: apiClientFactory,
            session: session,
            persistence: persistence,
            config: config.value,
            reachability: reachability,
            backgroundBroker: backgroundBroker
        )
        return SessionScope(
            context: context,
            permit: permit,
            graph: graph,
            operations: SessionScopeOperations(
                activate: { [graph] in await graph.activate() },
                quiesce: { [graph] in await graph.quiesce() },
                resume: { [graph] in await graph.resume() },
                invalidate: { [graph] in await graph.invalidate() }
            )
        )
    }
}

#if !os(iOS)
private struct SessionHostNotificationAuthorizer: NotificationAuthorizerProtocol {
    func currentStatus() async -> NotificationPermissionStatus { .denied }
    func requestAuthorization() async -> NotificationAuthorizationOutcome { .denied }
    func requestProvisionalAuthorization() async -> NotificationAuthorizationOutcome { .denied }
}
#endif
