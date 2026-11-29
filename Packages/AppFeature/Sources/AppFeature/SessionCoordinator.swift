// swiftlint:disable file_length
// The session state machine, its cancellation/generation guards, and the
// account-scoped feature-repository accessors form one cohesive owner carved
// out of the former AppModel god object (WP-ARCH-02b). Splitting it further
// would fragment a single lifetime responsibility across files.
import AIFeature
import AuthKit
import CoreKit
import EngagementFeature
import Foundation
import LibraryFeature
import Models
import Networking
import NotificationsFeature
import Observation
import OnboardingFeature
import PaywallFeature
import Persistence
import QuizFeature
import ReaderFeature
import SettingsFeature
import SocialFeature
import SyncEngine
#if os(iOS)
import WidgetKit
#endif

/// How a sign-out transaction may end when the provider's local sign-out fails.
private enum SessionEndKind {
    /// An ordinary sign-out: hand the session back and say it failed.
    case reversible
    /// The server deleted the account: never resume.
    case accountDeleted
    /// The server deactivated the account: never quiesce, never resume.
    case accountDeactivated
}

private enum SessionTransitionTarget: Equatable {
    case signedIn(SessionIdentity)
    case signedOut

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.signedOut, .signedOut):
            true
        case (.signedIn(let lhs), .signedIn(let rhs)):
            lhs.subject == rhs.subject
        default:
            false
        }
    }
}

/// The single lifetime owner of the authenticated session state machine.
///
/// WP-ARCH-02b carves the ~12-property session-transition state machine out of
/// the composition root into this narrow `@Observable` scope. It owns the active
/// account scope, the transition/sign-out tasks and generations, and vends every
/// account-scoped feature repository/service by reading the active private graph
/// (falling back to the process-scope guest graph where a public surface exists).
///
/// Splitting session state into its own observable narrows invalidation
/// fan-out: a view that reads only `sessionScopePhase` no longer re-renders when
/// navigation state (selected tab, modal, pending route) mutates on `AppRouter`,
/// and vice versa.
@Observable
@MainActor
final class SessionCoordinator {

    // MARK: - Collaborators

    @ObservationIgnored let environment: AppEnvironment
    @ObservationIgnored let router: AppRouter
    @ObservationIgnored weak var appModel: AppModel?
    /// Distinguishes "never bound" (a construction-order programming error) from
    /// "bound, then the AppModel was released" (benign teardown). `appModel` is
    /// weak, so a `nil` read alone cannot tell the two apart.
    @ObservationIgnored private var didBindAppModel = false
    @ObservationIgnored
    private let sessionFeatureModelsBuilder:
        @MainActor (SessionScope, AppModel) -> SessionFeatureModels
    /// Publishes into the App Group the one thing the Share and Action
    /// extensions need to name a capture's account, and takes it away again
    /// when the session ends (D2-EXTENSION-ATTRIBUTION). Injectable so a test
    /// writes a hermetic suite rather than the group the device shares.
    @ObservationIgnored private let captureIdentity: SharedCaptureIdentityStore
    /// The launch's purge settlement, and the gate it keeps: no scope opens for
    /// an account a purge is owed for (LAUNCH-PURGE, CL-027). Also where a
    /// server-reported deletion records its debt (REMOTE-DELETE, CL-026).
    @ObservationIgnored private let owedPurge: any AccountPurgeDebtSettling
    /// The device-level notice the signed-out entry surface reads once.
    @ObservationIgnored private let lifecycleNotices: any AccountLifecycleNoticeStoring
    /// Removes the app's Spotlight index. Production calls
    /// `environment.spotlightIndexer.removeAll()`; a test records it (SPOTLIGHT).
    @ObservationIgnored private let removeSpotlightIndex: @MainActor () async -> Void
    /// Held while a deleted account's session is being ended, so repeat signals
    /// and the 403s the teardown's own requests draw start nothing new.
    @ObservationIgnored private var isEndingDeletedAccount = false
    /// Held for the WHOLE end of a deleted or deactivated account's session:
    /// its sign-out AND `endClosedAccountSession`. A failed local sign-out
    /// hands the session back signed in, so between those two steps the auth
    /// observer's reconcile would otherwise find a signed-in account with no
    /// scope and prepare one (or settle the deletion's own purge debt). The end
    /// also closes the scope BEFORE it waits on Core Spotlight (V5-45), and the
    /// session stays signed in until its last step, so in that wait a reconcile
    /// starts nothing either (no launch-purge settlement, no transition), and a
    /// transition already in flight publishes no scope for the account.
    /// Counted, so one end finishing never releases another still running.
    @ObservationIgnored private var closedAccountEndsInFlight = 0
    private var isEndingClosedAccountSession: Bool { closedAccountEndsInFlight > 0 }
    @ObservationIgnored private var didRemoveSpotlightForLaunchPurge = false
    /// Counts the scopes this process has made active: the only way content
    /// reaches the Spotlight index is `startSpotlightIndexing()` over an active
    /// scope. A removal made with no scope active records the count it ran at,
    /// so one teardown never removes the index twice (V5-22): the launch
    /// purge's removal and the sign-out that ends the restored deleted account
    /// are one teardown. A removal is only ever recorded with no scope active,
    /// and a scope that resumes after a failed sign-out was active throughout,
    /// so a resumed scope's teardown always finds the count unrecorded.
    @ObservationIgnored private var spotlightActivationEpoch: UInt64 = 0
    @ObservationIgnored private var spotlightRemovedAtEpoch: UInt64?

    // MARK: - Session-transition state machine

    private(set) var activeSessionScope: SessionScope?
    private var sessionFeatureModelsStorage: SessionFeatureModels?
    private(set) var sessionScopePhase: SessionScopePhase = .none
    @ObservationIgnored private var sessionTransitionTask: Task<Void, Never>?
    @ObservationIgnored private var sessionTransitionTarget: SessionTransitionTarget?
    @ObservationIgnored private var sessionTransitionID: UUID?
    @ObservationIgnored private var sessionPreparationGeneration: UInt64 = 0
    @ObservationIgnored private var signOutTask: Task<Bool, Never>?
    /// What the sign-out transaction in flight is for, while one runs.
    @ObservationIgnored private var signOutKindInFlight: SessionEndKind?
    private(set) var isCoordinatingSignOut = false
    public private(set) var showsSignOutFailure = false
    /// Held while a sign-out started from the Reauth surface is unconfirmed,
    /// so a sign-out that fails leaves that surface up (REAUTH-SIGNOUT, CL-090).
    private(set) var isHoldingReauthSurface = false

    /// Display name resolved from the Cognito id_token JWT; owned here because it
    /// is written and cleared by the session transition, not by presentation.
    private(set) var displayName: String = ""

    @ObservationIgnored private var spotlightIndexTask: Task<Void, Never>?
    @ObservationIgnored private var spotlightIndexTaskID: UUID?

    // MARK: - Init

    init(
        environment: AppEnvironment,
        router: AppRouter,
        sessionFeatureModelsBuilder:
            @escaping @MainActor (SessionScope, AppModel) -> SessionFeatureModels,
        captureIdentity: SharedCaptureIdentityStore = SharedCaptureIdentityStore(),
        owedPurge: any AccountPurgeDebtSettling = NoopAccountPurgeDebtSettlement(),
        lifecycleNotices: any AccountLifecycleNoticeStoring = UserDefaultsAccountLifecycleNoticeStore(),
        spotlightRemoval: (@MainActor () async -> Void)? = nil
    ) {
        self.environment = environment
        self.router = router
        self.sessionFeatureModelsBuilder = sessionFeatureModelsBuilder
        self.captureIdentity = captureIdentity
        self.owedPurge = owedPurge
        self.lifecycleNotices = lifecycleNotices
        self.removeSpotlightIndex = spotlightRemoval ?? { [indexer = environment.spotlightIndexer] in
            await indexer.removeAll()
        }
    }

    /// Binds the composition root and starts observing session transitions.
    /// Called once from `AppModel.init` after the coordinator is stored.
    func bind(appModel: AppModel) {
        self.appModel = appModel
        didBindAppModel = true
        // WIPER (CL-025): a sign-out may only wipe the store of the account
        // that signs out, so no wiper is bound until a scope activates. The
        // launch composition's shared-store wiper is never the one that runs.
        clearUnsyncedRetentionWiper()
        // REMOTE-DELETE (CL-026): a `403 account_deleted` for the current
        // account ends its session from here.
        environment.session.serverDeletedAccountHandler = { [weak self] accountID in
            self?.serverReportedAccountDeleted(accountID)
        }
        observeAPIObservationSessionTransitions()
    }

    // MARK: - Authentication entry gate

    /// Authentication entry must stay closed until every A-owned scope has
    /// finished teardown. `SessionManager` may publish `.signedOut` before the
    /// app-level transaction or an auth-observer transition has completed.
    var canPresentSignedOutEntry: Bool {
        environment.session.authState == .signedOut
            && !isCoordinatingSignOut
            && sessionScopePhase == .none
            && activeSessionScope == nil
    }

    // MARK: - Sign-out

    /// Runs one idempotent reversible sign-out transaction.
    func signOut() async {
        await runSignOut(.reversible)
    }

    /// Ends the session for an account the SERVER has confirmed deleted.
    ///
    /// The difference from ``signOut()`` is what happens when the provider's
    /// LOCAL sign-out fails. That path is deliberately reversible — it resumes
    /// the scope, resumes the work permit, re-arms Spotlight indexing and hands
    /// the user back a signed-in session with a "sign out failed" notice —
    /// because an ordinary sign-out that could not complete locally should not
    /// strand the user. For a deleted account it is the wrong answer twice
    /// over: the app resumes posting for an account the server has removed
    /// (nothing may post for it afterwards), and the signed-out entry surface
    /// that carries the deletion confirmation is never constructed, so the only
    /// thing the user is shown is a generic sign-out error over a purged
    /// device. The account is gone whether or not Cognito's local sign-out
    /// succeeded, so this ends the session either way.
    func signOutAfterAccountDeletion() async {
        closedAccountEndsInFlight += 1
        defer { closedAccountEndsInFlight -= 1 }
        await runSignOut(.accountDeleted)
        // Unconditional, and idempotent: after a clean sign-out there is
        // nothing left to end. It also covers the case where an ordinary
        // sign-out was already in flight and this call merely joined it.
        await endClosedAccountSession(.accountDeleted)
    }

    /// Ends the session for an account the SERVER has confirmed deactivated
    /// (DEACTIVATE, CL-028), and sends nothing more for it.
    ///
    /// Two things the ordinary sign-out does are wrong here. It quiesces the
    /// scope, and quiescing unregisters the device with
    /// `POST /book/me/devices/unregister`, whose account guard REACTIVATES a
    /// deactivated account (`me/devices/unregister/route.ts:13`,
    /// `account-guard-policy.ts:15-20`); and when the provider's local sign-out
    /// fails it resumes the scope, whose next request reactivates it too. So
    /// this closes the scope for good FIRST, without quiescing it, and ends the
    /// session whatever the local sign-out returns. `SessionScope.invalidate()`
    /// sends no request (W5-NOTIFY-PUSH keeps it that way).
    func signOutAfterAccountDeactivation() async {
        closedAccountEndsInFlight += 1
        defer { closedAccountEndsInFlight -= 1 }
        await runSignOut(.accountDeactivated)
        await endClosedAccountSession(.accountDeactivated)
    }

    private func runSignOut(_ kind: SessionEndKind) async {
        if environment.session.authState == .signedOut, activeSessionScope == nil,
           sessionTransitionTask == nil {
            endSessionFeatureModels()
            showsSignOutFailure = false
            environment.apiObservationHealthRecorder.transition(to: .signedOut)
            router.isGuestMode = false
            clearAccountPresentationState(closingCaptureWindows: true)
            return
        }
        if let signOutTask {
            _ = await signOutTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            await self?.performSignOutTransaction(kind) ?? false
        }
        signOutTask = task
        signOutKindInFlight = kind
        _ = await task.value
        signOutTask = nil
        signOutKindInFlight = nil
    }

    /// Closes a session whose account the server deleted or deactivated,
    /// whatever the provider managed to do. Does nothing when the session has
    /// already ended.
    private func endClosedAccountSession(_ kind: SessionEndKind) async {
        guard activeSessionScope != nil || environment.session.authState != .signedOut else {
            showsSignOutFailure = false
            return
        }
        if kind == .accountDeactivated {
            // First, while this scope's wiper is still bound: a deactivated
            // account comes back, so its unsynced writes are kept and only its
            // rebuildable cache goes, exactly as a sign-out would leave it.
            environment.session.endSessionForDeactivatedAccount()
        }
        // V5-45: indexing and background work stop and the scope closes
        // before anything waits on Core Spotlight's reply.
        await cancelSpotlightIndexing()
        await cancelAccountBackgroundWork()
        environment.apiObservationHealthRecorder.transition(to: .signedOut)
        endSessionFeatureModels()
        if let scope = activeSessionScope {
            // Invalidate, never resume: the work permit closes for good so
            // nothing can post for the deleted account.
            await scope.invalidate()
        }
        activeSessionScope = nil
        sessionScopePhase = .none
        await removeSpotlightIndexOncePerTeardown()
        displayName = ""
        router.isGuestMode = false
        router.showAuthGate = false
        clearAccountPresentationState(closingCaptureWindows: true)
        // Locally and unconditionally signed out: the entry surface that reads
        // the recorded notice is only constructed from `.signedOut`.
        if kind == .accountDeleted {
            environment.session.endSessionForDeletedAccount()
        }
        showsSignOutFailure = false
    }

    private func performSignOutTransaction(_ kind: SessionEndKind = .reversible) async -> Bool {
        guard !isCoordinatingSignOut else { return false }
        showsSignOutFailure = false
        isCoordinatingSignOut = true
        defer { isCoordinatingSignOut = false }

        await cancelSessionTransition()
        await cancelSpotlightIndexing()
        await cancelAccountBackgroundWork()
        let scope = activeSessionScope
        if let scope, kind == .accountDeactivated {
            // Closed for good before anything else, never quiesced: quiescing
            // unregisters through a route that reactivates the account.
            sessionScopePhase = .quiescing
            await scope.invalidate()
        } else if let scope {
            sessionScopePhase = .quiescing
            await scope.quiesce()
        }

        let succeeded = await environment.session.signOut()
        if succeeded {
            environment.apiObservationHealthRecorder.transition(to: .signedOut)
            endSessionFeatureModels()
            if let scope { await scope.invalidate() }
            activeSessionScope = nil
            sessionScopePhase = .none
            displayName = ""
            router.isGuestMode = false
            router.showAuthGate = false
            clearAccountPresentationState(closingCaptureWindows: true)
            await removeSpotlightIndexOncePerTeardown()
        } else if kind != .reversible {
            // The account is deleted or deactivated server-side. Resuming the
            // scope here would re-open the work permit for an account that no
            // longer exists (or, deactivated, reactivate it with its next
            // request), and reporting a sign-out failure would bury what the
            // user actually needs to be told. Close the scope for good instead;
            // `endClosedAccountSession(_:)` finishes the session state.
            if let scope { await scope.invalidate() }
            activeSessionScope = nil
            sessionScopePhase = .none
        } else if let scope {
            await scope.resume()
            activeSessionScope = scope
            sessionScopePhase = .active
            showsSignOutFailure = true
            startSpotlightIndexing()
        } else {
            sessionScopePhase = .none
            showsSignOutFailure = true
        }
        return succeeded
    }

    func dismissSignOutFailure() {
        showsSignOutFailure = false
    }

    // MARK: - Deleted accounts (REMOTE-DELETE, LAUNCH-PURGE, SPOTLIGHT)

    /// The server refused one of the current account's requests with
    /// `403 account_deleted`: the account was deleted on the web or by an admin
    /// (CL-026). `SessionManager.accountDeletedByServer(forAccountID:)` has
    /// already bound the signal to the current account; this does not check
    /// it a second time.
    ///
    /// Synchronous up to the teardown, and the teardown is not awaited here:
    /// the signal arrives inside a request, and the teardown waits for this
    /// account's work (a sync drain) that may be waiting on that same request.
    /// In order:
    /// 1. single-flight: repeat signals, and the 403s the teardown's own
    ///    requests draw, start nothing;
    /// 2. the purge debt is recorded BEFORE anything is torn down, so the next
    ///    launch purges the account's storage even if this process dies;
    /// 3. the notice says the account was deleted and that nothing was removed
    ///    yet, because nothing has measured a removal;
    /// 4. the session ends through the deleted-account teardown, which never
    ///    resumes the scope, whatever the provider's local sign-out returns.
    ///
    /// A deletion the Settings flow is itself completing is left to it: it
    /// records its own debt and a notice from what its purge measured. So is
    /// the deleted-account teardown it then runs: that teardown quiesces the
    /// scope, whose APNs unregister the server refuses with the same 403, and
    /// a second debt and a "nothing removed yet" notice would replace the
    /// notice its purge measured.
    private func serverReportedAccountDeleted(_ accountID: String) {
        guard !isEndingDeletedAccount,
              signOutKindInFlight != .accountDeleted,
              let identity = environment.session.currentIdentity,
              activeSessionFeatureModels?.settings.isDangerousOperationInProgress != true else { return }
        isEndingDeletedAccount = true
        let context = activeSessionScope?.context
            ?? AccountContext(identity: identity, config: environment.validatedConfig)
        owedPurge.recordDebt(AccountPurgeDebt(accountID: accountID, storageNamespace: context.storageNamespace))
        lifecycleNotices.record(.deletedOnServer)
        Task { @MainActor [weak self] in
            await self?.signOutAfterAccountDeletion()
            self?.isEndingDeletedAccount = false
        }
    }

    /// The session restored an account a purge is owed for: its deletion was
    /// confirmed, and the purge that followed was interrupted (CL-027). Its
    /// scope never opens. The purge runs first (or the launch's attempt is
    /// joined), the notice says what that purge measured, and the session ends
    /// with the token mirror and the provider session cleared.
    private func endRestoredDeletedAccount(_ identity: SessionIdentity) async {
        guard !isEndingDeletedAccount else { return }
        isEndingDeletedAccount = true
        defer { isEndingDeletedAccount = false }
        await owedPurge.settleOwedPurge()
        await removeSpotlightIndexForLaunchPurge()
        let measured = owedPurge.launchOutcome.flatMap { $0.accountID == identity.subject ? $0 : nil }
        // Without this launch's measurement (a debt a server-reported deletion
        // recorded in this same process), nothing was removed yet.
        lifecycleNotices.record(measured?.notice ?? .deletedOnServer)
        await signOutAfterAccountDeletion()
    }

    /// SPOTLIGHT (CL-161): whenever a launch finds an owed purge, the app's
    /// Spotlight index goes with it, once per launch. The settlement that
    /// removed the account's storage has no index to remove: the indexer is
    /// this layer's.
    private func removeSpotlightIndexForLaunchPurge() async {
        guard owedPurge.launchOutcome != nil, !didRemoveSpotlightForLaunchPurge else { return }
        didRemoveSpotlightForLaunchPurge = true
        // Under an active scope this is not that scope's teardown: its indexing
        // goes on after this removal, so its own end still removes the index.
        if activeSessionScope == nil {
            spotlightRemovedAtEpoch = spotlightActivationEpoch
        }
        await removeSpotlightIndex()
    }

    // MARK: - Reauth surface (STEPUP, REAUTH-SIGNOUT)

    /// Whether the app's Reauth sheet is up: a step-up the shell hosts (not
    /// one a sheet hosts in place), or a sign-out from it that has not been
    /// confirmed.
    var presentsReauthSurface: Bool {
        environment.session.stepUpPresentation == .sheet || isHoldingReauthSurface
    }

    /// The Reauth surface's sign-out, through this coordinator's sign-out
    /// transaction (invariant 16): a failure raises the SignOutFailure alert
    /// and the surface stays until a sign-out is confirmed.
    func signOutFromReauthSurface() async {
        isHoldingReauthSurface = true
        await signOut()
        if !showsSignOutFailure { isHoldingReauthSurface = false }
    }

    /// The reader closed the Reauth surface: nothing is confirmed, nothing is
    /// replayed, and the session stays as it is.
    func dismissReauthSurface() {
        isHoldingReauthSurface = false
        environment.session.cancelStepUp()
    }

    // MARK: - API observation

    /// Returns only bounded, already-sanitized API health for tests and a later
    /// internal diagnostics surface. No account identifier is retained.
    func apiObservationHealthSnapshot() -> APIObservationHealthSnapshot {
        environment.apiObservationHealthRecorder.snapshot()
    }

    /// Clears synchronously in Observation's will-change callback, then rearms
    /// against the new auth state on the main actor. Requests started before the
    /// transition carry the older generation and are rejected on completion.
    private func observeAPIObservationSessionTransitions() {
        let recorder = environment.apiObservationHealthRecorder
        let session = environment.session
        withObservationTracking {
            _ = session.authState
        } onChange: { [weak self, recorder] in
            recorder.beginSessionTransition()
            Task { @MainActor [weak self, recorder] in
                guard let self else { return }
                recorder.completeSessionTransition(
                    to: AppEnvironment.apiObservationSessionState(for: self.environment.session.authState)
                )
                self.observeAPIObservationSessionTransitions()
                await self.reconcileCurrentSession()
            }
        }
    }

    // MARK: - Session reconciliation

    /// Deterministic test seam and the sole auth-observer reconciliation path.
    func reconcileCurrentSession() async {
        guard !isCoordinatingSignOut, !isEndingClosedAccountSession else { return }
        await removeSpotlightIndexForLaunchPurge()
        let target: SessionTransitionTarget
        switch environment.session.authState {
        case .signedIn(let identity):
            let context = AccountContext(identity: identity, config: environment.validatedConfig)
            if let activeMatchingScope,
               activeMatchingScope.context.accountID == context.accountID,
               activeMatchingScope.context.environmentNamespace == context.environmentNamespace,
               sessionTransitionTask == nil {
                installSessionFeatureModels(for: activeMatchingScope)
                sessionScopePhase = .active
                return
            }
            // LAUNCH-PURGE (CL-027): never a scope for an account a purge is
            // owed for, in either order of the launch race.
            if owedPurge.owesPurge(forAccountID: identity.subject) {
                await endRestoredDeletedAccount(identity)
                return
            }
            target = .signedIn(identity)
        case .signedOut:
            if canPresentSignedOutEntry,
               sessionTransitionTask == nil,
               sessionTransitionTarget == nil,
               sessionTransitionID == nil {
                return
            }
            target = .signedOut
        case .unknown, .reauthRequired, .reconnecting:
            return
        }

        if let task = sessionTransitionTask, sessionTransitionTarget == target {
            await task.value
            return
        }
        if sessionTransitionTask != nil {
            await cancelSessionTransition()
        }
        guard !isCoordinatingSignOut else { return }

        sessionPreparationGeneration &+= 1
        let generation = sessionPreparationGeneration
        let transitionID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSessionTransition(target, generation: generation)
            self.finishSessionTransition(transitionID)
        }
        sessionTransitionID = transitionID
        sessionTransitionTarget = target
        sessionTransitionTask = task
        await task.value
    }

    private func performSessionTransition(
        _ target: SessionTransitionTarget,
        generation: UInt64
    ) async {
        switch target {
        case .signedIn(let identity):
            await prepareScope(for: identity, generation: generation)
        case .signedOut:
            await tearDownForAuthoritativeSignedOut()
        }
    }

    private func prepareScope(for identity: SessionIdentity, generation: UInt64) async {
        bindPendingNavigationRequest(to: identity.subject)
        let context = AccountContext(identity: identity, config: environment.validatedConfig)
        if let activeSessionScope,
           activeSessionScope.context.accountID == context.accountID,
           activeSessionScope.context.environmentNamespace == context.environmentNamespace,
           activeSessionScope.state == .active,
           sessionCanPublish(context, generation: generation) {
            installSessionFeatureModels(for: activeSessionScope)
            sessionScopePhase = .active
            return
        }

        if let oldScope = activeSessionScope {
            let preservesPendingNavigation = oldScope.context.accountID == context.accountID
            sessionScopePhase = .quiescing
            activeSessionScope = nil
            endSessionFeatureModels()
            // V5-45: cancel and invalidate before waiting on Core Spotlight; the
            // removal is still awaited here, so none of it outlives into the
            // next account's scope.
            await cancelSpotlightIndexing()
            await cancelAccountBackgroundWork()
            await oldScope.invalidate()
            await removeSpotlightIndexOncePerTeardown()
            // A switch to another account ends the old account's session (its
            // capture window closes); re-preparing the same account does not.
            clearAccountPresentationState(
                preservingPendingNavigation: preservesPendingNavigation,
                closingCaptureWindows: !preservesPendingNavigation
            )

            // A production SessionManager requires A's sign-out transaction to
            // finish before B can authenticate. If an unsupported/test-only
            // identity replacement bypasses that boundary, fail closed instead
            // of constructing B after A's authenticated teardown opportunity is
            // already gone.
            guard oldScope.context.accountID == context.accountID else {
                sessionScopePhase = .failure
                return
            }
        }

        guard sessionCanPublish(context, generation: generation) else {
            sessionScopePhase = .none
            return
        }
        sessionScopePhase = .preparing
        let builder = environment.scopeBuilder

        do {
            let scope = try await builder(context)
            guard sessionCanPublish(context, generation: generation) else {
                await scope.invalidate()
                if generation == sessionPreparationGeneration { sessionScopePhase = .none }
                return
            }
            await scope.activate()
            guard sessionCanPublish(context, generation: generation),
                  scope.state == .active else {
                await scope.invalidate()
                if generation == sessionPreparationGeneration { sessionScopePhase = .none }
                return
            }
            activeSessionScope = scope
            spotlightActivationEpoch &+= 1
            installSessionFeatureModels(for: scope)
            installUnsyncedRetentionWiper(for: scope)
            #if DEBUG
            if AppModel.isHermeticDeferredAuthUITest() {
                scope.graph?.preferences.onboardingCompleted = true
            }
            #endif
            sessionScopePhase = .active
            hydrateDisplayName()
            router.showAuthGate = false
            router.isGuestMode = false
            // D2-EXTENSION-ATTRIBUTION. The extensions are separate processes
            // with no access to this account's tokens, and must not guess: with
            // nothing published they stage a capture as explicitly unattributed
            // and the app asks on import. Published here — from an ACTIVATED
            // scope, so it names an account this device is really signed into —
            // and removed by `clearAccountPresentationState` on every path
            // out, so a fingerprint cannot outlive its session. Publishing also
            // opens (or, on a relaunch, keeps) this account's capture session
            // window, which only an authoritative end of the session closes.
            captureIdentity.publish(accountSubject: context.accountID)
            scope.graph?.analytics.track(.appOpen)
            startSpotlightIndexing()
        } catch is CancellationError {
            if generation == sessionPreparationGeneration {
                sessionScopePhase = .none
            }
        } catch {
            if generation == sessionPreparationGeneration {
                activeSessionScope = nil
                endSessionFeatureModels()
                // The Recovery retry is still bound to this same proven
                // identity, so preserve its exact request until retry,
                // cancellation, sign-out, or an account mismatch. The session
                // is still valid, so its capture window stays open (CL-029).
                clearAccountPresentationState(preservingPendingNavigation: true, closingCaptureWindows: false)
                sessionScopePhase = .failure
            }
        }
    }

    private func cancelSessionTransition() async {
        guard let task = sessionTransitionTask else { return }
        sessionPreparationGeneration &+= 1
        task.cancel()
        await task.value
    }

    private func finishSessionTransition(_ transitionID: UUID) {
        guard sessionTransitionID == transitionID else { return }
        sessionTransitionTask = nil
        sessionTransitionTarget = nil
        sessionTransitionID = nil
    }

    private func sessionCanPublish(
        _ context: AccountContext,
        generation: UInt64
    ) -> Bool {
        !Task.isCancelled
            && generation == sessionPreparationGeneration
            && !isCoordinatingSignOut
            && !isEndingClosedAccountSession
            && environment.session.currentIdentity?.subject == context.accountID
    }

    private func tearDownForAuthoritativeSignedOut() async {
        let scope = activeSessionScope
        activeSessionScope = nil
        endSessionFeatureModels()
        sessionScopePhase = .quiescing
        // V5-45: cancel and invalidate before waiting on Core Spotlight.
        await cancelSpotlightIndexing()
        await cancelAccountBackgroundWork()
        if let scope {
            await scope.invalidate()
        }
        await removeSpotlightIndexOncePerTeardown()
        sessionScopePhase = .none
        displayName = ""
        clearAccountPresentationState(closingCaptureWindows: true)
    }

    /// - Parameter closingCaptureWindows: `true` only on an authoritative end
    ///   of the account's session (a confirmed sign-out, a deleted or
    ///   deactivated account's end, a switch to another account, an
    ///   authoritative signed-out state). A scope failure under a still-valid
    ///   session passes `false`: clearing the published name never closes the
    ///   account's capture session window (CL-029).
    private func clearAccountPresentationState(
        preservingPendingNavigation: Bool = false,
        closingCaptureWindows: Bool
    ) {
        // Navigation surface (tabs, stacks, modal, pending route, auth gate) is
        // owned by the router; reset it there.
        router.clearNavigationState(preservingPendingNavigation: preservingPendingNavigation)
        // The name the Share and Action extensions stamp captures with. It is
        // this account's, so it goes when this account's session does: a
        // fingerprint left behind would let an extension attribute a capture to
        // somebody nobody is signed in as.
        captureIdentity.clear()
        if closingCaptureWindows {
            captureIdentity.closeSessionWindows()
        }
        // Non-navigation presentation state owned by the composition root.
        showsSignOutFailure = false
        isHoldingReauthSurface = false
        appModel?.resetExtensionInboxPresentation()
        IntentActionStore.shared.pendingRoute = nil
        IntentActionStore.shared.pendingAudioPlay = nil
        #if canImport(UIKit)
        QuickActionBridge.shared.pendingShortcutType = nil
        #endif
        #if os(iOS)
        // WidgetKit may otherwise keep an already-materialized A timeline or
        // control value visible after the app has closed A's presentation gate.
        WidgetCenter.shared.reloadAllTimelines()
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadAllControls()
        }
        #endif
    }

    private func cancelAccountBackgroundWork() async {
        #if os(iOS)
        await environment.platform.backgroundSyncCoordinator.cancelActiveWork()
        #endif
    }

    // MARK: - Unsynced-retention wiper (WIPER, CL-025)

    /// Binds the sign-out wiper to `scope`'s OWN account store
    /// (`accounts/<namespace>/ChapterFlow.private.store`) for as long as the
    /// scope is active. It wipes only that account's rebuildable cache, keeps
    /// its unsynced writes, and refuses any other account.
    private func installUnsyncedRetentionWiper(for scope: SessionScope) {
        guard let persistence = scope.graph?.persistence else { return }
        let accountID = scope.context.accountID
        environment.session.unsyncedRetentionWiper = { userId in
            guard userId == accountID else { return nil }
            return try UserDataWipe.wipeCacheRetainingUnsyncedWrites(
                userId: userId,
                context: persistence.controller.mainContext
            )
        }
    }

    /// No scope is active, so no sign-out may wipe anything.
    private func clearUnsyncedRetentionWiper() {
        environment.session.unsyncedRetentionWiper = nil
    }

    // MARK: - Active scope authority

    /// The sole private-presentation authority. Auth state and the immutable
    /// scope context must agree synchronously; deferred reconciliation is never
    /// allowed to keep vending the prior account's graph.
    private var activeMatchingScope: SessionScope? {
        guard sessionScopePhase == .active,
              let scope = activeSessionScope,
              scope.state == .active,
              let identity = environment.session.currentIdentity else {
            return nil
        }
        switch environment.session.authState {
        case .signedIn(let signedInIdentity):
            guard signedInIdentity.subject == identity.subject else { return nil }
        case .reauthRequired, .reconnecting:
            break
        case .unknown, .signedOut:
            return nil
        }
        let currentContext = AccountContext(identity: identity, config: environment.validatedConfig)
        guard scope.context.accountID == currentContext.accountID,
              scope.context.environmentNamespace == currentContext.environmentNamespace else {
            return nil
        }
        return scope
    }

    private var activeGraph: SessionPrivateGraph? {
        activeMatchingScope?.graph
    }

    /// The account a staged extension capture may be imported into right now.
    ///
    /// `nil` whenever no active matching scope exists — signed out, mid
    /// teardown, or a scope built for another environment. A capture is HELD
    /// then rather than placed: an import writes into one account's own store,
    /// and with no account named there is nothing to write into and nobody to
    /// ask. Reads the same `activeMatchingScope` every other private
    /// dependency does, so it can never vend the previous account's graph.
    ///
    /// The inbox lives in THIS scope's own store (`graph.persistence`, opened
    /// for its namespace under Application Support) under a key minted from
    /// its account id, the id the account erasure is handed. The scope's
    /// `keyValueStore` is the App Group suite, and is passed only as the
    /// legacy store its old captures move out of.
    var activeCaptureDestination: CaptureImportDestination? {
        guard let scope = activeMatchingScope, let graph = scope.graph,
              graph.persistence.matches(storageNamespace: scope.context.storageNamespace),
              let inbox = ImportedCaptureInbox(
                  accountStore: graph.persistence,
                  accountID: scope.context.accountID,
                  legacyStore: graph.keyValueStore
              ) else { return nil }
        return CaptureImportDestination(
            fingerprint: AccountFingerprint.of(accountSubject: scope.context.accountID),
            inbox: inbox,
            permit: scope.permit
        )
    }

    /// Where a staged capture may go, or the OBSERVED reason there is nowhere.
    ///
    /// ``activeCaptureDestination`` alone could not say which: it is `nil` when
    /// the reader is signed out, and equally `nil` while a scope is preparing
    /// and — persistently — when one failed to build. Every one of those was
    /// reported to the reader as "Waiting for you to sign in", which for a valid
    /// session whose scope failed is an inference the package forbids one file
    /// away (``UnattributedCaptureReason/noPublishedIdentity``). Only the
    /// signed-out case is read from the session state itself.
    var captureDestinationState: CaptureDestinationState {
        if let destination = activeCaptureDestination { return .ready(destination) }
        switch environment.session.authState {
        case .signedOut:
            return .signedOut
        case .signedIn, .reauthRequired, .reconnecting, .unknown:
            // A session exists (or has not been determined) but its account is
            // not open here. That is all this can honestly say.
            return .accountNotReady
        }
    }

    var hasActiveMatchingSessionScope: Bool {
        activeMatchingScope != nil
    }

    var activeScopeInstanceID: UUID? {
        activeMatchingScope?.context.instanceID
    }

    /// The active scope's stable feature-model owner, or `nil` when private
    /// presentation authority is closed or the stored generation is stale.
    var activeSessionFeatureModels: SessionFeatureModels? {
        guard let activeScopeInstanceID,
              sessionFeatureModelsStorage?.scopeID == activeScopeInstanceID else {
            return nil
        }
        return sessionFeatureModelsStorage
    }

    var requiredSessionFeatureModels: SessionFeatureModels {
        guard let activeSessionFeatureModels else {
            preconditionFailure(
                "Session feature model requested without an active matching session scope"
            )
        }
        return activeSessionFeatureModels
    }

    /// Drops the scope's feature models, first ending what they put on
    /// surfaces outside the app's own screens — the streak countdown on the lock
    /// screen, a queued celebration. Every teardown path comes through here, so
    /// the withdrawal happens before another scope can be built (invariant 10).
    private func endSessionFeatureModels() {
        sessionFeatureModelsStorage?.endScope()
        sessionFeatureModelsStorage = nil
        // WIPER (CL-025): the scope's sign-out wiper ends with it.
        clearUnsyncedRetentionWiper()
    }

    private func installSessionFeatureModels(for scope: SessionScope) {
        guard sessionFeatureModelsStorage?.scopeID != scope.context.instanceID else { return }
        // `bind(appModel:)` runs inside `AppModel.init` before any transition is
        // driven, so a missing bind is a genuine construction-order defect.
        precondition(didBindAppModel, "SessionCoordinator must be bound to its AppModel before use")
        // `appModel` is weak. A session transition pins *this* coordinator alive
        // through its local strong `self`, but nothing keeps the owning AppModel
        // alive for the transition's duration — so the AppModel can be released
        // mid-flight (e.g. a torn-down test fixture, or app teardown). When that
        // happens there is nothing left to install feature models into, so abort
        // the transition quietly instead of trapping on the now-nil weak ref.
        guard let appModel else { return }
        sessionFeatureModelsStorage = sessionFeatureModelsBuilder(scope, appModel)
    }

    private var requiredGraph: SessionPrivateGraph {
        guard let graph = activeGraph else {
            preconditionFailure("Account-private dependency requested without an active matching session scope")
        }
        return graph
    }

    // MARK: - Account-scoped feature repositories & services

    /// Public-only when signed out; account-scoped when the matching scope is active.
    var libraryRepository: any LibraryRepository {
        activeGraph?.libraryRepository ?? environment.guest.libraryRepository
    }

    /// Shared repository for the Book Detail screen.
    var bookDetailRepository: any BookDetailRepository {
        activeGraph?.bookDetailRepository ?? environment.guest.bookDetailRepository
    }

    var socialRepository: any SocialRepository { requiredGraph.socialRepository }
    var aiRepository: any AIRepository { requiredGraph.aiRepository }
    var readerRepository: any ReaderRepository { requiredGraph.readerRepository }
    var quizRepository: any QuizRepository { requiredGraph.quizRepository }
    var annotationRepository: any AnnotationRepository { requiredGraph.annotationRepository }
    var reviewsRepository: ReviewsRepository { requiredGraph.reviewsRepository }
    var onboardingRepository: any OnboardingRepository { requiredGraph.onboardingRepository }
    var settingsRepository: any SettingsRepository { requiredGraph.settingsRepository }
    var storeKitService: StoreKitService { requiredGraph.storeKitService }
    var entitlementService: EntitlementService { requiredGraph.entitlementService }
    var apnsManager: APNSRegistrationManager { requiredGraph.apnsManager }
    var notificationSettingsModel: NotificationSettingsModel { requiredGraph.notificationSettingsModel }
    var notificationInboxModel: NotificationInboxModel { requiredGraph.notificationInboxModel }
    var preferences: AppPreferences { requiredGraph.preferences }
    var keyValueStore: KeyValueStore { requiredGraph.keyValueStore }
    var workPermit: SessionWorkPermit { requiredGraph.permit }
    var dailyGoalStore: DailyGoalStore { requiredGraph.dailyGoalStore }
    var audioPlayerModel: AudioPlayerModel { requiredGraph.audioPlayerModel }

    var activeAudioPlayerModel: AudioPlayerModel? {
        activeGraph?.audioPlayerModel
    }

    /// Drains the offline write outbox when connectivity is restored.
    var syncStatus: SyncStatus? { activeGraph?.syncEngine.status }

    var downloadInfoProvider: (any DownloadInfoProviding)? {
        activeGraph?.downloadManager
    }

    /// The production analytics sink — shared across all feature models.
    var analytics: any AnalyticsClient {
        activeGraph?.analytics ?? environment.guest.analytics
    }

    /// The active account identity used by account-bound UI collaborators.
    var activeAccountID: String { requiredGraph.context.accountID }

    /// Full immutable authority passed only to private collaborators that require it.
    var activeAccountContext: AccountContext { requiredGraph.context }

    /// The active account's download coordinator. Guest/public UI never receives it.
    var activeDownloadManager: DownloadManager { requiredGraph.downloadManager }

    // MARK: - Paywall factories

    /// Creates a fresh `PaywallModel` for the given context, wired to the
    /// account's rejection memory so the needs-help state survives relaunch.
    func makePaywallModel(context: PaywallContext) -> PaywallModel {
        let graph = requiredGraph
        return PaywallModel(
            storeKitService: graph.storeKitService,
            apiClient: graph.apiClient,
            analytics: graph.analytics,
            context: context,
            rejectionMemory: graph.entitlementService.rejectionMemory
        )
    }

    /// Creates a fresh `SubscriptionManagementModel`, seeded with the account's
    /// lease-honored cached entitlement (so a Pro opening the screen offline sees
    /// Pro on the first frame, never a Free flash; CL-049) and wired to the
    /// account's rejection memory for the needs-help state (CL-051).
    func makeSubscriptionManagementModel() -> SubscriptionManagementModel {
        let graph = requiredGraph
        return SubscriptionManagementModel(
            storeKitService: graph.storeKitService,
            apiClient: graph.apiClient,
            seed: graph.entitlementService.honoredEntitlement,
            rejectionMemory: graph.entitlementService.rejectionMemory
        )
    }

    // MARK: - Spotlight indexing

    /// Fetches the library catalog and chapter index off the main thread and
    /// submits them to Core Spotlight. Idempotent — safe to call on every sign-in
    /// and whenever the library reloads.
    func startSpotlightIndexing() {
        guard let scope = activeMatchingScope,
              let repo = scope.graph?.libraryRepository else {
            return
        }
        spotlightIndexTask?.cancel()
        let indexer = environment.spotlightIndexer
        let scopeID = scope.context.instanceID
        let taskID = UUID()
        spotlightIndexTaskID = taskID
        let task = Task(priority: .utility) { [weak self] in
            defer { self?.finishSpotlightIndexing(taskID) }
            do {
                async let catalogTask = repo.getCatalog()
                async let searchTask = repo.getSearchIndex()
                let (catalog, searchIndex) = try await (catalogTask, searchTask)
                try Task.checkCancellation()
                guard self?.activeScopeInstanceID == scopeID else { return }
                await indexer.index(books: catalog, searchBooks: searchIndex.books)
            } catch {
                // Spotlight indexing is best-effort; never surface errors to the user.
            }
        }
        spotlightIndexTask = task
    }

    private func finishSpotlightIndexing(_ taskID: UUID) {
        guard spotlightIndexTaskID == taskID else { return }
        spotlightIndexTask = nil
        spotlightIndexTaskID = nil
    }

    private func cancelSpotlightIndexing() async {
        guard let task = spotlightIndexTask else { return }
        spotlightIndexTask = nil
        spotlightIndexTaskID = nil
        task.cancel()
        await task.value
    }

    /// The one Spotlight removal a session end makes (V5-22, V5-45): every
    /// teardown removes through the `removeSpotlightIndex` seam (production:
    /// `environment.spotlightIndexer.removeAll()`), and each calls this only
    /// after it cancelled indexing and background work and invalidated the
    /// scope. Skipped when no scope became active since the last removal: then
    /// nothing can have been indexed since, and the removal already ran for
    /// this teardown (the launch purge's removal before the restored deleted
    /// account's sign-out).
    private func removeSpotlightIndexOncePerTeardown() async {
        guard spotlightRemovedAtEpoch != spotlightActivationEpoch else { return }
        spotlightRemovedAtEpoch = spotlightActivationEpoch
        await removeSpotlightIndex()
    }

    // MARK: - Pending intent / navigation replay

    /// Executes the pending intent after a successful sign-in.
    func replayPendingIntent(readingFlowSetter: (ReadingFlow) -> Void) async {
        guard activeMatchingScope != nil else { return }
        let intent = router.pendingAuthIntent

        switch intent {
        case .startBook(let bookId, let variantFamily):
            let repository = bookDetailRepository
            let reply: StartBookResponse
            do {
                // A 2xx confirms the start; the reply carries no reading state.
                reply = try await repository.startBook(id: bookId)
            } catch {
                // If start fails (e.g. no entitlement), just navigate to library so
                // the user can see the book detail with the paywall.
                router.selectedTab = .library
                break
            }
            // Confirmed: open only a chapter the server named. With none readable
            // the user stays where they are (never the Library fallback, which
            // means "not started", and never a default chapter 1).
            if let chapterNumber = await resolveChapterNumber(
                bookId: bookId, reply: reply, repository: repository
            ) {
                readingFlowSetter(ReadingFlow(
                    bookId: bookId,
                    chapterNumber: chapterNumber,
                    variantFamily: variantFamily
                ))
            }

        case .none:
            break
        }
        router.pendingAuthIntent = .none
        router.isGuestMode = false
    }

    /// Replays one exact external route after the matching account scope is
    /// active. The request remains pending if authority is not yet available.
    func replayPendingNavigationRequest() {
        router.replayPendingNavigationRequest(
            hasActiveScope: activeMatchingScope != nil,
            activeAccountID: activeMatchingScope?.context.accountID
        )
    }

    /// Binds the pending route to the authenticating account so a replay under a
    /// different account is rejected. Session-owned; delegates to the router.
    private func bindPendingNavigationRequest(to accountID: String) {
        router.bindPendingNavigationRequest(to: accountID)
    }

    /// The chapter the server named after a confirmed start: the re-read
    /// state's `currentChapterId` resolved against the manifest (`getBook`),
    /// else the start reply's `progress.currentChapterNumber`, else `nil`.
    private func resolveChapterNumber(
        bookId: String,
        reply: StartBookResponse,
        repository: any BookDetailRepository
    ) async -> Int? {
        if let state = try? await repository.getBookState(id: bookId),
           state.stateStatus == .started,
           let chapterId = state.state.currentChapterId,
           let manifest = try? await repository.getBook(id: bookId),
           let chapter = manifest.chapters.first(where: { $0.chapterId == chapterId }) {
            return chapter.number
        }
        return reply.currentChapterNumber
    }

    // MARK: - Display name

    /// Resolves and caches the display name from the stored id_token JWT.
    func hydrateDisplayName() {
        // 1. JWT claims (Cognito stores the name attribute).
        if let token = environment.session.currentIdToken(),
           let profile = UserProfile.from(idToken: token),
           !profile.displayName.isEmpty {
            displayName = profile.displayName
            return
        }
        // 2. Optional display username from the verified Cognito identity.
        if case .signedIn(let user) = environment.session.authState, !user.username.isEmpty {
            displayName = user.username
            return
        }
        displayName = "Reader"
    }
}
