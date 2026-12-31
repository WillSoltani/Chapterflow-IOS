import SwiftUI
import Observation
import CoreKit
import Models
import AuthKit
import Networking
import Persistence
import PaywallFeature
import LibraryFeature
import CoreSpotlight
#if canImport(UIKit)
import NotificationsFeature
#endif

/// The top-level observable app state that drives `AppRootView`.
///
/// WP-ARCH-02b shrinks this to a thin **session-lifecycle coordinator**. It owns
/// three stable collaborators — the immutable process container
/// (``AppEnvironment``), the navigation scope (``AppRouter``), and the session
/// state machine (``SessionCoordinator``) — plus a handful of composition-root
/// presentation flags. Every account-scoped feature repository/service lives on
/// ``SessionCoordinator``; every navigation destination lives on ``AppRouter``.
/// The forwarding accessors below preserve the historical navigation and
/// lifecycle API without re-storing that state here.
@Observable
@MainActor
public final class AppModel {

    #if DEBUG
    private static let deferredAuthUITestKey = "CF_UITEST_DEFERRED_AUTH"

    static func isHermeticDeferredAuthUITest(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[deferredAuthUITestKey] == "1"
            && environment["CF_STUB_SERVER"] == "1"
            && environment["CF_HERMETIC_TEST_CONFIGURATION"] == "1"
            && environment["CF_UITEST_BYPASS_AUTH"] != "1"
    }

    private static let pendingVerificationUITestKey = "CF_UITEST_PENDING_VERIFICATION"

    /// Leaves the pending verification a person who signed up and relaunched
    /// would hold, so a hermetic journey can reach Welcome's Verify entry. Cognito
    /// is never contacted there, so no real sign-up can get it to that state.
    static func seedPendingVerificationForUITest(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        store: any PendingVerificationStoring = UserDefaultsPendingVerificationStore()
    ) {
        guard let email = environment[pendingVerificationUITestKey], !email.isEmpty,
              environment["CF_STUB_SERVER"] == "1",
              environment["CF_HERMETIC_TEST_CONFIGURATION"] == "1",
              environment["CF_UITEST_BYPASS_AUTH"] != "1" else { return }
        store.save(PendingVerification(username: "app-uitest", email: email))
    }
    #endif

    // MARK: - Stable collaborators

    /// The immutable process-scope dependency container.
    @ObservationIgnored let environment: AppEnvironment

    /// The single authoritative owner of the app-shell navigation surface
    /// (per-tab stacks, selected tab, modal enum, pending prerequisite route).
    /// Held directly so the composition seam test can assert exactly one
    /// navigation scope and no directly-stored per-tab `Router`s.
    @ObservationIgnored let router: AppRouter

    /// The single lifetime owner of the authenticated session state machine and
    /// every account-scoped feature repository/service.
    @ObservationIgnored let sessionCoordinator: SessionCoordinator

    // MARK: - Composition-root presentation state

    /// `true` when a Reading Focus filter is active. Written by `consumeFocusFilter()`
    /// on every foreground activation. `AppRootView` uses this to overlay non-reading tabs.
    public var isReadingFocusActive: Bool = false

    /// What the last extension-outbox drain measured. `nil` before the first
    /// drain of this launch — which is "not yet looked", not "nothing there".
    public internal(set) var captureImport: CaptureImportSummary?

    /// The captures the signed-in account holds, newest first. Read back from
    /// the account's own store after each drain, so it shows what is stored
    /// rather than what the drain believed it stored.
    public internal(set) var capturedItems: [ImportedCapture] = []

    /// `true` while the captures screen is presented.
    public var showCapturedItems: Bool = false

    /// `true` while the banner reporting the last drain is on screen.
    ///
    /// It is the only way into the captures screen this package owns, so it
    /// does not time out while something is waiting on the reader — a held
    /// capture that flashed past for four seconds would be a capture they never
    /// learn about. A drain that only imported does time out: that one is a
    /// receipt, not a request.
    public var showCaptureBanner: Bool = false

    /// Completes a local purge a confirmed account deletion owed but did not
    /// finish. Read once per launch, before the session is reconciled.
    @ObservationIgnored private let owedPurge: any AccountPurgeDebtSettling

    /// Guards process-long lifecycle hooks from duplicate starts.
    @ObservationIgnored private var didActivateRequiredServices = false
    @ObservationIgnored private var didStartRootServices = false

    // MARK: - Init

    public convenience init(
        config: ValidatedAppConfig,
        persistence: AppPersistenceResources,
        authService: AuthService,
        session: SessionManager
    ) {
        self.init(
            config: config,
            persistence: persistence,
            authService: authService,
            session: session,
            accountPersistenceLoader: DefaultAccountPersistenceLoader(),
            scopeBuilder: nil,
            sessionFeatureModelsBuilder: nil
        )
    }

    init(
        config validatedConfig: ValidatedAppConfig,
        persistence: AppPersistenceResources,
        authService: AuthService,
        session: SessionManager,
        accountPersistenceLoader: any AccountPersistenceLoading,
        scopeBuilder injectedScopeBuilder: (@MainActor (AccountContext) async throws -> SessionScope)?,
        sessionFeatureModelsBuilder injectedSessionFeatureModelsBuilder:
            (@MainActor (SessionScope, AppModel) -> SessionFeatureModels)? = nil,
        // The launch purge also erases the process's book-cover cache (CL-176):
        // Persistence cannot reach LibraryFeature, so the eraser is composed here.
        owedPurge: any AccountPurgeDebtSettling = LiveAccountPurgeDebtSettlement(
            purge: AccountStoragePurge(eraseBookArtworkCache: { await BookArtworkCache.eraseAll() })
        ),
        captureIdentity: SharedCaptureIdentityStore = SharedCaptureIdentityStore(),
        lifecycleNotices: any AccountLifecycleNoticeStoring = UserDefaultsAccountLifecycleNoticeStore(),
        spotlightRemoval: (@MainActor () async -> Void)? = nil
    ) {
        self.owedPurge = owedPurge
        let environment = AppEnvironment(
            config: validatedConfig,
            persistence: persistence,
            authService: authService,
            session: session,
            accountPersistenceLoader: accountPersistenceLoader,
            scopeBuilder: injectedScopeBuilder
        )
        self.environment = environment
        let router = AppRouter()
        self.router = router
        let defaultBuilder: @MainActor (SessionScope, AppModel) -> SessionFeatureModels = { scope, model in
            guard let graph = scope.graph else {
                preconditionFailure("Active production scope must publish its private graph")
            }
            return SessionFeatureModels(
                scopeID: scope.context.instanceID,
                graph: graph,
                onSignOut: { [weak model] in await model?.signOut() },
                onAccountDeleted: { [weak model] in await model?.signOutAfterAccountDeletion() },
                // STEPUP (OD-13): the delete sheet confirms this account in place.
                accountStepUp: AccountStepUp(session: session, accountID: scope.context.accountID),
                onAccountDeactivated: { [weak model] in await model?.signOutAfterAccountDeactivation() }
            )
        }
        sessionCoordinator = SessionCoordinator(
            environment: environment,
            router: router,
            sessionFeatureModelsBuilder: injectedSessionFeatureModelsBuilder ?? defaultBuilder,
            captureIdentity: captureIdentity,
            owedPurge: owedPurge,
            lifecycleNotices: lifecycleNotices,
            spotlightRemoval: spotlightRemoval
        )

        #if DEBUG
        applyLaunchArguments()
        Self.seedPendingVerificationForUITest()
        #endif
        sessionCoordinator.bind(appModel: self)
    }

    // MARK: - Lifecycle

    /// Activates process-long services after the graph factory has successfully
    /// configured the required session boundary. Repeated calls are harmless.
    func activateRequiredServices() {
        guard !didActivateRequiredServices else { return }
        didActivateRequiredServices = true
        #if os(iOS)
        environment.platform.metricKitSubscriber.register()
        environment.session.registerBackgroundRefresh()
        environment.platform.backgroundSyncCoordinator.registerBackgroundTasks()
        #endif
        Task { [weak self] in
            // WP-COVER-02: point the App Group publisher at the staged-cover
            // slot the widgets read. It is what PRUNES that slot — a cover
            // staged for a book the reader has left is an image of something
            // they are no longer reading — so a process that publishes without
            // it could leave one standing. Attached here, once, for the life of
            // the process.
            //
            // FIRST in this task, and in the SAME task as the purge below,
            // because the purge erases through that same publisher. Two
            // unstructured tasks would have no order between them: the purge
            // could reach `eraseSharedState()` before the slot was attached,
            // where the artwork half of its answer is vacuously true. Ordering
            // them is not what makes the erasure correct — `AppGroupAccountPurge`
            // removes the directory through the container it was handed, which
            // is what covers a publisher that was never configured at all, and
            // `artworkIsRemovedEvenWhenThePublisherHasNoSlot` drives exactly
            // that. This just stops the app relying on that redundancy.
            //
            // `artworkStoreIsWiredAtStartup` holds this shape, not merely this
            // written order: it fails if either call stops being awaited where
            // it stands, or if a closure closes between them — which is what
            // splitting these back into two sibling tasks looks like.
            await SharedStateWriter.shared.configure(artworkStore: .production())
            // Before any session is reconciled: a purge owed by a deletion that
            // was interrupted belongs to an account that is already gone, and
            // nothing may hold its store while the directory is removed. If the
            // session restored that same account, the reconcile below ends it
            // signed out instead of opening its scope (LAUNCH-PURGE, CL-027);
            // the coordinator holds the same gate for a restore that lands
            // first, through the auth observer.
            await self?.owedPurge.settleOwedPurge()
            await self?.sessionCoordinator.reconcileCurrentSession()
        }
    }

    /// Starts non-critical root services exactly once after bootstrap publishes
    /// the configured graph.
    public func startRootServices() {
        guard !didStartRootServices else { return }
        didStartRootServices = true
        wirePushRouting()
        // Cold-launch replay seam: App Intents / AppDelegate write a pending
        // quick action (entry #6), an App Intent route (entry #7) and the Reading
        // Focus flag (entry #7b) BEFORE the scene reaches `.active`, so the
        // `scenePhase` change never fires for the initial value. Entry #7 has the
        // same shape for a second reason: `AppRootView` reads its route through
        // `.onChange`, which does not deliver a value that was already present at
        // the first body pass — and a Siri cold launch can land `perform()`
        // before that pass, which silently dropped the route the phrase named.
        // Consume all three here on first render — each is consume-and-clear /
        // idempotent, so the later `.active` foreground pass and the `.onChange`
        // that follows find nothing to replay (exactly-once).
        consumeQuickAction()
        consumePendingIntentRoute()
        consumeFocusFilter()
        consumeHermeticIntentInvocation()
        // The staged extension captures, for the same reason and on the same
        // seam. The drain ran only from two `.onChange` handlers — `scenePhase`
        // and `sessionScopePhase` — and both need a TRANSITION. On a cold launch
        // where no scope ever activates (signed out, or a scope that failed to
        // build) neither fired, so nothing looked at the outbox, the captures
        // banner never rose, and the banner is the only route to the captures
        // screen. The two states this app draws for exactly that reader —
        // "Waiting for you to sign in" and "Waiting for your account to open" —
        // were unreachable in the states they describe, and the share sheet's
        // promise that ChapterFlow "will add it to your captures the next time
        // you open the app" was not kept on that open. A signed-out capture is
        // also the most common source of an unattributed row, the one row
        // D2-EXTENSION-ATTRIBUTION requires to be put in front of the reader.
        //
        // Safe to run alongside the later `.active` / scope-activation passes:
        // a drain places only what it confirms and clears only what it placed,
        // so a repeat finds the capture already held rather than filing it twice.
        Task { await importStagedCaptures() }
        Task { await environment.appConfigService.refresh() }
        Task(priority: .utility) {
            IntentDonationManager.update()
        }
    }

    /// Drops every trace of the previous account's captures from presentation
    /// state. Invoked by ``SessionCoordinator`` during account teardown so one
    /// reader's captured text cannot still be on screen for the next.
    ///
    /// This clears what is DISPLAYED, never what is stored: the account's own
    /// capture store and the staged rows in the App Group both survive a
    /// sign-out untouched, because they are the reader's work.
    func resetExtensionInboxPresentation() {
        captureImport = nil
        capturedItems = []
        showCapturedItems = false
        showCaptureBanner = false
    }

    // MARK: - Session-lifecycle forwards

    public func signOut() async { await sessionCoordinator.signOut() }
    /// Ends the session for an account the server confirmed deleted. See
    /// ``SessionCoordinator/signOutAfterAccountDeletion()``.
    public func signOutAfterAccountDeletion() async {
        await sessionCoordinator.signOutAfterAccountDeletion()
    }
    /// Ends the session for an account the server confirmed deactivated. See
    /// ``SessionCoordinator/signOutAfterAccountDeactivation()``.
    public func signOutAfterAccountDeactivation() async {
        await sessionCoordinator.signOutAfterAccountDeactivation()
    }
    public func dismissSignOutFailure() { sessionCoordinator.dismissSignOutFailure() }
    var presentsReauthSurface: Bool { sessionCoordinator.presentsReauthSurface }
    func signOutFromReauthSurface() async { await sessionCoordinator.signOutFromReauthSurface() }
    func dismissReauthSurface() { sessionCoordinator.dismissReauthSurface() }
    /// DEGRADE (CL-031): a corrupt or unreadable token mirror blocks the
    /// signed-in shell with one action, `resetDegradedLocalAuth()`.
    var presentsLocalAuthDegradedState: Bool {
        environment.session.localAuthDegrade != nil && environment.session.currentIdentity != nil
    }
    func resetDegradedLocalAuth() async { await environment.session.resetDegradedLocalAuth() }
    func reconcileCurrentSession() async { await sessionCoordinator.reconcileCurrentSession() }

    var activeSessionScope: SessionScope? { sessionCoordinator.activeSessionScope }
    var sessionScopePhase: SessionScopePhase { sessionCoordinator.sessionScopePhase }
    var canPresentSignedOutEntry: Bool { sessionCoordinator.canPresentSignedOutEntry }
    var isCoordinatingSignOut: Bool { sessionCoordinator.isCoordinatingSignOut }
    public var showsSignOutFailure: Bool { sessionCoordinator.showsSignOutFailure }
    public var displayName: String { sessionCoordinator.displayName }
    var hasActiveMatchingSessionScope: Bool { sessionCoordinator.hasActiveMatchingSessionScope }
    var activeScopeInstanceID: UUID? { sessionCoordinator.activeScopeInstanceID }
    var activeSessionFeatureModels: SessionFeatureModels? { sessionCoordinator.activeSessionFeatureModels }
    var requiredSessionFeatureModels: SessionFeatureModels { sessionCoordinator.requiredSessionFeatureModels }

    public func startSpotlightIndexing() { sessionCoordinator.startSpotlightIndexing() }
    public func hydrateDisplayName() { sessionCoordinator.hydrateDisplayName() }

    func replayPendingIntent(readingFlowSetter: (ReadingFlow) -> Void) async {
        await sessionCoordinator.replayPendingIntent(readingFlowSetter: readingFlowSetter)
    }

    func replayPendingNavigationRequest() {
        sessionCoordinator.replayPendingNavigationRequest()
    }

    /// Returns only bounded, already-sanitized API health for tests and a later
    /// internal diagnostics surface. No account identifier is retained.
    public func apiObservationHealthSnapshot() -> APIObservationHealthSnapshot {
        sessionCoordinator.apiObservationHealthSnapshot()
    }

    var apiObservationHealthRecorder: APIObservationHealthRecorder {
        environment.apiObservationHealthRecorder
    }

    // MARK: - Process-scope environment forwards

    public var authService: AuthService { environment.authService }
    public var session: SessionManager { environment.session }
    public var reachability: ReachabilityService { environment.reachability }
    public var appConfigService: AppConfigService { environment.appConfigService }
    public var reviewPromptController: ReviewPromptController { environment.reviewPromptController }

    /// Explicitly public guest state; never reads historical unprefixed account keys.
    var guestKeyValueStore: KeyValueStore { environment.guest.presentationStores.keyValueStore }
    var guestPreferences: AppPreferences { environment.guest.presentationStores.preferences }
    var guestWorkPermit: SessionWorkPermit { environment.guest.workPermit }

    #if os(iOS)
    var bgSyncCoordinator: BackgroundSyncCoordinator { environment.platform.backgroundSyncCoordinator }
    #endif

    // MARK: - Navigation forwards (owned by AppRouter)

    public var isGuestMode: Bool {
        get { router.isGuestMode }
        set { router.isGuestMode = newValue }
    }

    public var showAuthGate: Bool {
        get { router.showAuthGate }
        set { router.showAuthGate = newValue }
    }

    public var pendingAuthIntent: AuthGateIntent {
        get { router.pendingAuthIntent }
        set { router.pendingAuthIntent = newValue }
    }

    /// The one exact external request waiting for private-scope authority.
    var pendingNavigationRequest: AppNavigationRequest? { router.pendingNavigationRequest }

    public var selectedTab: AppTab {
        get { router.selectedTab }
        set { router.selectedTab = newValue }
    }

    /// Set when a Handoff activity should open the reader immediately.
    var pendingHandoffFlow: ReadingFlow? {
        get { router.pendingHandoffFlow }
        set { router.pendingHandoffFlow = newValue }
    }

    public var pendingPairAcceptCode: String {
        get { router.pendingPairAcceptCode }
        set { router.pendingPairAcceptCode = newValue }
    }

    /// Opens global search. The hardware-keyboard ⌘F shortcut's one action.
    public func showGlobalSearch() { router.showGlobalSearch() }

    public var homeRouter: Router { router.homeRouter }
    public var libraryRouter: Router { router.libraryRouter }
    public var reviewsRouter: Router { router.reviewsRouter }
    public var profileRouter: Router { router.profileRouter }
    public var settingsRouter: Router { router.settingsRouter }

    public var showPaywall: Bool {
        get { router.showPaywall }
        set { router.showPaywall = newValue }
    }

    public var paywallContext: PaywallContext {
        get { router.paywallContext }
        set { router.paywallContext = newValue }
    }

    public var showSubscriptionManagement: Bool {
        get { router.showSubscriptionManagement }
        set { router.showSubscriptionManagement = newValue }
    }

    public var showNotificationInbox: Bool {
        get { router.showNotificationInbox }
        set { router.showNotificationInbox = newValue }
    }

    /// Whether the blocked-people list is presented.
    ///
    /// Settings is where it is reached from, because a blocked person is
    /// filtered out of every surface that would otherwise lead to them —
    /// including the partner screen that carries the app's only Unblock control.
    public var showBlockedPeople: Bool {
        get { router.showBlockedPeople }
        set { router.showBlockedPeople = newValue }
    }

    /// Presents the paywall with an exact context in one atomic mutation.
    public func presentPaywall(context: PaywallContext) {
        router.presentPaywall(context: context)
    }

    // MARK: - Guest browse mode

    /// Transitions into guest mode: the user browses the catalog without signing in.
    public func enterGuestMode() {
        router.enterGuestMode()
    }

    /// Captures a gated-action intent and presents the auth gate sheet.
    public func requestAuth(intent: AuthGateIntent) {
        router.requestAuth(intent: intent)
    }

    /// Explicit user cancellation is the only pre-consumption path that drops
    /// an exact pending route.
    public func cancelPendingAuthNavigation() {
        router.cancelPendingAuthNavigation()
    }

    // MARK: - Deep-link handling

    public func handle(url: URL) {
        guard let link = DeepLink(url: url) else { return }
        handle(deepLink: link)
    }

    public func handle(deepLink: DeepLink) {
        router.handle(
            deepLink: deepLink,
            hasActiveScope: hasActiveMatchingSessionScope,
            currentAccountID: environment.session.currentIdentity?.subject,
            authIsSignedOutOrUnknown: authIsSignedOutOrUnknown
        )
    }

    /// Routes one App Intent destination — the same forward, with the same
    /// session facts, as a deep link. Entry #7 of the WP-NAV-02 catalog.
    public func handle(intentRoute: IntentRoute) {
        router.handle(
            intentRoute: intentRoute,
            hasActiveScope: hasActiveMatchingSessionScope,
            currentAccountID: environment.session.currentIdentity?.subject,
            authIsSignedOutOrUnknown: authIsSignedOutOrUnknown
        )
    }

    private var authIsSignedOutOrUnknown: Bool {
        switch environment.session.authState {
        case .unknown, .signedOut:
            return true
        case .signedIn, .reauthRequired, .reconnecting:
            return false
        }
    }

    // MARK: - Push notification routing

    /// Wires the `PushRoutingBridge` so incoming notification taps are routed
    /// through `handle(url:)`. Call once at app startup (from `AppRootView.task`).
    public func wirePushRouting() {
        #if canImport(UIKit)
        PushRoutingBridge.shared.onNotificationTapped = { [weak self] url in
            self?.handle(url: url)
        }
        #endif
    }

    // MARK: - DEBUG hermetic auth

    #if DEBUG
    var canCompleteDeferredHermeticAuth: Bool {
        Self.isHermeticDeferredAuthUITest() && environment.session.authState == .signedOut
    }

    @discardableResult
    func completeDeferredHermeticSignIn() -> Bool {
        guard canCompleteDeferredHermeticAuth,
              let identity = SessionIdentity(
                subject: "uitest-user-123",
                username: "Test User",
                email: nil,
                source: .hermeticUITest
              ) else {
            return false
        }
        let tokens = StoredTokens(
            idToken: "eyJhbGciOiJub25lIn0.eyJzdWIiOiJ1aXRlc3QtdXNlci0xMjMiLCJuYW1lIjoiVGVzdCBVc2VyIiwiZXhwIjo5OTk5OTk5OTk5fQ.",
            accessToken: "hermetic-access-token",
            refreshToken: "hermetic-refresh-token",
            expiresAt: .distantFuture
        )
        do {
            try environment.session.establishHermeticSession(identity: identity, tokens: tokens)
            return true
        } catch {
            return false
        }
    }
    #endif
}
