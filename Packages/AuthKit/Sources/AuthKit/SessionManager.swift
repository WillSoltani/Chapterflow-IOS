import CoreKit
import Foundation
import Networking
import Observation
import Persistence
/// The single authority for Cognito session state and the token mirror.
@Observable
@MainActor
public final class SessionManager {
    public internal(set) var authState: AuthState
    public internal(set) var currentIdentity: SessionIdentity?

    /// Set when the local auth mirror is corrupt or unreadable and the session
    /// has degraded to read-only with a typed reason
    /// (D2-CORRUPTION-POLICY = READ_ONLY_DEGRADE_CONSENTED_RESET). The corrupt
    /// bytes are retained; only ``resetLocalAuthState(consent:)`` clears them.
    public internal(set) var localAuthDegrade: LocalAuthDegradeReason?

    /// The unsynced-write retention warning produced by the most recent
    /// sign-out (D2-UNSYNCED-SIGNOUT = RETAIN_ENCRYPTED_ACCOUNT_BOUND_AND_WARN),
    /// or `nil` when the last sign-out retained nothing. UI copy is owned by the
    /// presentation layer per DESIGN_LANGUAGE_SPEC.
    public internal(set) var lastUnsyncedRetentionWarning: UnsyncedRetentionWarning?

    /// Injected by the persistence-owning composition layer (AppFeature) so
    /// sign-out can wipe the rebuildable server cache while RETAINING the
    /// signed-out account's unsynced writes and surfacing a typed warning.
    /// `SessionCoordinator` binds it to the active scope's own account store
    /// when the scope activates and removes it when the scope ends (WIPER,
    /// CL-025). When unset, sign-out clears only the token mirror.
    @ObservationIgnored
    public var unsyncedRetentionWiper: (@MainActor @Sendable (String) throws -> UnsyncedRetentionWarning?)?

    /// Installed by `SessionCoordinator`: ends the session of an account the
    /// server reported deleted (REMOTE-DELETE, SessionManager+AccountDeletion.swift).
    @ObservationIgnored
    public var serverDeletedAccountHandler: (@MainActor (String) -> Void)?

    let tokenStore: any TokenStoring
    let authService: AuthService?
    /// The device-level notice and mirror-debt records (SessionEndRecords.swift).
    @ObservationIgnored var sessionRecords: SessionEndRecords = .inert

    /// Restoration lifecycle and local-evidence state (SessionManager+Restoration.swift).
    var restorationPhase: SessionRestorationStatus = .idle
    var unverifiedLocalEvidenceSubject: String?

    @ObservationIgnored private let testRefresher: (any TokenRefreshing)?
    @ObservationIgnored var hermeticSignOut: (@MainActor @Sendable () async -> Bool)? = nil
    @ObservationIgnored private(set) var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var restorationTask: Task<Void, Never>?
    /// Also carries an in-session step-up's re-authentication, so a sign-out
    /// waits for it exactly as it waits for a sign-in.
    @ObservationIgnored var signInFlight: SignInFlight?
    @ObservationIgnored var refreshFlight: RefreshFlight?
    @ObservationIgnored var stepUpWaiters: [UUID: StepUpWaiter] = [:]
    /// In-session step-up (StepUpReauthentication.swift, OD-13): the waiters a
    /// surface hosts in place, the last attempt's outcome, each waiter's
    /// deadline, and how long a waiter may wait.
    var inlineStepUpWaiterIDs: Set<UUID> = []
    public internal(set) var stepUpAttempt: StepUpAttemptState = .idle
    @ObservationIgnored var stepUpAttemptPresentation: StepUpPresentation?
    @ObservationIgnored var stepUpDeadlines: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var stepUpWaiterDeadline: Duration = .seconds(300)
    @ObservationIgnored private(set) var isSigningOut = false
    /// The one time authority for the restore and token-acquisition deadlines.
    @ObservationIgnored var sessionClock: any Clock<Duration> = ContinuousClock()
    @ObservationIgnored var restorationDeadlineTask: Task<Void, Never>?
    /// Device-clock skew measured from the last token Cognito minted (TokenFreshness.swift).
    @ObservationIgnored var tokenFreshness = TokenFreshness()

    public init(authService: AuthService) {
        self.authService = authService
        self.tokenStore = authService.tokenStore
        self.testRefresher = nil
        self.authState = .unknown
        self.currentIdentity = nil
        self.sessionRecords = authService.sessionRecords
    }

#if DEBUG
    public init(
        tokenStore: any TokenStoring,
        refresher: any TokenRefreshing = StubTokenRefresher()
    ) {
        self.authService = nil
        self.tokenStore = tokenStore
        self.testRefresher = refresher
        self.authState = .signedOut
        self.currentIdentity = nil
    }
#endif

    init(
        tokenStore: any TokenStoring,
        refresher: any TokenRefreshing,
        testIdentity: SessionIdentity
    ) {
        self.authService = nil
        self.tokenStore = tokenStore
        self.testRefresher = refresher
        self.authState = .signedIn(testIdentity)
        self.currentIdentity = testIdentity
    }

    init(authService: AuthService, testIdentity: SessionIdentity) {
        self.authService = authService
        self.tokenStore = authService.tokenStore
        self.testRefresher = nil
        self.authState = .signedIn(testIdentity)
        self.currentIdentity = testIdentity
        self.sessionRecords = authService.sessionRecords
    }

    func establishSessionForTesting(
        identity: SessionIdentity,
        tokens: StoredTokens
    ) throws {
        _ = beginNewGeneration()
        try tokenStore.save(tokens)
        currentIdentity = identity
        authState = .signedIn(identity)
    }

    isolated deinit {
        restorationTask?.cancel()
        if let flight = refreshFlight {
            flight.task?.cancel()
            for continuation in flight.waiters.values {
                continuation.resume(throwing: CancellationError())
            }
        }
        for waiter in stepUpWaiters.values {
            waiter.continuation.resume(throwing: CancellationError())
        }
        for deadline in stepUpDeadlines.values { deadline.cancel() }
    }

    public func configure() throws {
        guard !isSigningOut else { throw AppError.unauthenticated }
        #if DEBUG
        if Self.isHermeticUITestBypass(environment: ProcessInfo.processInfo.environment) {
            establishHermeticUITestSession()
            return
        }
        #endif

        guard let authService else { return }
        try authService.configure()
        // Configuration may be called defensively more than once. Never let a
        // restoration task replace an already-authoritative live identity.
        guard currentIdentity == nil else { return }
        _ = startRestoration(using: authService)
    }

    func restoreSession() async {
        guard currentIdentity == nil else { return }
        guard let authService else {
            transitionToSignedOut(clearMirror: true)
            return
        }
        let task = startRestoration(using: authService)
        await task.value
    }

    /// Routes email sign-in through the same verified session boundary used by
    /// restoration and refresh.
    public func signIn(username: String, password: String) async throws {
        _ = try await runSignIn { service in
            try await service.signIn(username: username, password: password)
        }
    }

    /// Federated sign-in (Apple, Google) through the Cognito hosted UI. Same
    /// preconditions, generation discipline, `verify` and commit as email
    /// sign-in: this is the only place a federated session becomes `.signedIn`.
    ///
    /// Returns `false` when the reader closed the web sheet: nothing changed
    /// and nothing is reported. A provider the build does not offer throws
    /// before any session state moves.
    @discardableResult
    public func signIn(with provider: AuthProvider) async throws -> Bool {
        guard let authService, authService.federatedSignIn.offers(provider) else {
            throw AuthProviderError.unavailable(provider)
        }
        return try await runSignIn { service in try await service.signIn(with: provider) }
    }

    /// One sign-in flight. `operation` proves a session, or returns `nil` for a
    /// sign-in the reader cancelled. Anything else that fails leaves the app
    /// signed out with an empty mirror.
    private func runSignIn(
        _ operation: @escaping @MainActor (AuthService) async throws -> VerifiedSession?
    ) async throws -> Bool {
        // Cognito/Amplify does not support replacing one active user in place.
        // More importantly, A-owned teardown (including APNs unregister) needs
        // A's bearer token. Require the app's existing deterministic sign-out
        // transaction to finish before any B sign-in may begin.
        guard !isSigningOut,
              signInFlight == nil,
              currentIdentity == nil,
              authState == .unknown || authState == .signedOut,
              let authService else {
            throw AppError.unauthenticated
        }
        let generation = beginNewGeneration()
        currentIdentity = nil
        if authState != .signedOut { authState = .signedOut }

        let flightID = UUID()
        let task = Task { @MainActor [authService] in try await operation(authService) }
        signInFlight = SignInFlight(id: flightID, generation: generation, task: task)

        do {
            let candidate = try await task.value
            clearSignInFlight(flightID)
            guard generation == sessionGeneration else { throw CancellationError() }
            guard let candidate else { return false }
            try commit(candidate, generation: generation)
            return true
        } catch {
            clearSignInFlight(flightID)
            guard generation == sessionGeneration else { throw CancellationError() }
            await failClosed(generation: generation, using: authService)
            throw error
        }
    }

    /// Invalidates in-flight work immediately, then reports signed out only
    /// after Amplify confirms that its local Cognito session was cleared.
    @discardableResult
    public func signOut() async -> Bool {
        guard !isSigningOut else { return false }
        let previousIdentity = currentIdentity
        let generation = beginNewGeneration()
        isSigningOut = true
        currentIdentity = nil
        authState = .unknown

        // Provider sign-in is a session-mutating operation. Let it settle before
        // clearing Amplify so a late completion cannot recreate a restorable
        // provider session after this sign-out reports success.
        if let pendingSignIn = signInFlight?.task {
            _ = await pendingSignIn.result
        }

        let outcome: CognitoSignOutOutcome
        if let hermeticSignOut {
            outcome = await hermeticSignOut() ? .signedOutLocally : .failedLocally
        } else if let authService {
            outcome = await authService.signOut()
        } else {
            outcome = .signedOutLocally
        }

        guard generation == sessionGeneration else {
            isSigningOut = false
            return false
        }
        isSigningOut = false
        switch outcome {
        case .signedOutLocally:
            // A sign-out is success only once a re-read finds the mirror gone.
            guard deleteMirrorConfirmed() else {
                // With an identity to hand back, a retry finishes the sign-out.
                if previousIdentity == nil { sessionRecords.mirrorDebt.record() }
                handBackSession(previousIdentity)
                return false
            }
            sessionRecords.mirrorDebt.settle()
            // Retain the signed-out account's unsynced writes (account-scoped,
            // data-protected) and surface a typed warning; clear only the
            // rebuildable cache.
            if let previousIdentity, let wiper = unsyncedRetentionWiper {
                lastUnsyncedRetentionWarning = (try? wiper(previousIdentity.subject)) ?? nil
            } else {
                lastUnsyncedRetentionWarning = nil
            }
            authState = .signedOut
            return true
        case .failedLocally:
            handBackSession(previousIdentity)
            return false
        }
    }

    /// A failed sign-out hands the session back, so nothing claims it ended.
    private func handBackSession(_ identity: SessionIdentity?) {
        if let identity {
            currentIdentity = identity
            authState = .signedIn(identity)
        } else {
            authState = .signedOut
        }
    }

    func clearSignInFlight(_ id: UUID) {
        guard signInFlight?.id == id else { return }
        signInFlight = nil
    }

    func startRestoration(using service: AuthService) -> Task<Void, Never> {
        guard !isSigningOut else { return Task {} }
        guard settleMirrorDebt() else {
            transitionToSignedOut(clearMirror: false)
            return Task {}
        }
        let generation = beginNewGeneration()
        currentIdentity = nil
        authState = .unknown
        restorationDidStart(generation: generation, using: service)

        let task = Task { [weak self, service, freshness = tokenFreshness] in
            let result: Result<VerifiedSession?, Error>
            do {
                result = .success(try await service.restoreSession(freshness: freshness))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            await self?.finishRestoration(result, generation: generation, service: service)
        }
        restorationTask = task
        return task
    }

    private func finishRestoration(
        _ result: Result<VerifiedSession?, Error>,
        generation: UInt64,
        service: AuthService
    ) async {
        guard generation == sessionGeneration else { return }
        restorationTask = nil
        restorationDeadlineTask?.cancel()

        switch result {
        case .success(.some(let candidate)):
            await applyRestoredSession(candidate, generation: generation, using: service)
        case .success(.none):
            await failClosed(generation: generation, using: service)
        case .failure(let error):
            if mirrorProvesPriorSession { recordSessionExpiry(after: error) }
            await handleRestorationFailure(error, generation: generation, using: service)
        }
    }

    func commit(_ candidate: VerifiedSession, generation: UInt64) throws {
        guard generation == sessionGeneration else { throw CancellationError() }
        try tokenStore.save(candidate.tokens)
        // The save replaced any item an earlier session end could not delete.
        sessionRecords.mirrorDebt.settle()
        guard generation == sessionGeneration else { throw CancellationError() }
        noteVerified(candidate)
        currentIdentity = candidate.identity
        authState = .signedIn(candidate.identity)
    }

    func failClosed(generation: UInt64, using service: AuthService) async {
        guard generation == sessionGeneration, !isSigningOut else { return }
        restorationPhase = .idle
        let closingGeneration = beginNewGeneration()
        isSigningOut = true
        clearMirrorOrRecordDebt()
        currentIdentity = nil
        authState = .signedOut
        _ = await service.signOut()
        isSigningOut = false
        guard closingGeneration == sessionGeneration else { return }
        authState = .signedOut
    }

    func transitionToSignedOut(clearMirror: Bool) {
        _ = beginNewGeneration()
        currentIdentity = nil
        authState = .signedOut
        if clearMirror { clearMirrorOrRecordDebt() }
    }

    @discardableResult
    private func beginNewGeneration() -> UInt64 {
        sessionGeneration &+= 1
        restorationTask?.cancel()
        restorationTask = nil
        invalidateRefreshFlight(with: AppError.unauthenticated)
        failAllStepUpWaiters(with: AppError.unauthenticated)
        return sessionGeneration
    }

    // MARK: - Refresh single-flight

    public func performRefresh() async throws -> StoredTokens {
        try await performRefresh(expectedAccountID: nil)
    }

    func performRefresh(expectedAccountID: String?) async throws -> StoredTokens {
        try Task.checkCancellation()
        let waiterID = UUID()
        let deadline = armTokenAcquisitionDeadline(for: waiterID)
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                registerRefreshWaiter(
                    waiterID,
                    expectedAccountID: expectedAccountID,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelRefreshWaiter(waiterID)
            }
        }
    }

    private func registerRefreshWaiter(
        _ waiterID: UUID,
        expectedAccountID: String?,
        continuation: CheckedContinuation<StoredTokens, Error>
    ) {
        guard !Task.isCancelled, let identity = currentIdentity,
              expectedAccountID == nil || identity.subject == expectedAccountID,
              authState != .signedOut, authState != .unknown else {
            continuation.resume(throwing: Task.isCancelled ? CancellationError() : AppError.unauthenticated)
            return
        }

        if var flight = refreshFlight,
           flight.generation == sessionGeneration,
           flight.identity.subject == identity.subject {
            flight.waiters[waiterID] = continuation
            refreshFlight = flight
            return
        }

        guard authService != nil || testRefresher != nil else {
            continuation.resume(throwing: AppError.unauthenticated)
            return
        }

        let flightID = UUID()
        let generation = sessionGeneration
        var flight = RefreshFlight(
            id: flightID,
            generation: generation,
            identity: identity,
            waiters: [waiterID: continuation],
            task: nil
        )

        let service = authService
        let refresher = testRefresher
        let task = Task { [weak self, service, refresher] in
            let result: Result<VerifiedSession, Error>
            do {
                if let service {
                    result = .success(try await service.refreshSession())
                } else if let refresher {
                    let tokens = try await refresher.performRefresh()
                    result = .success(VerifiedSession(identity: identity, tokens: tokens))
                } else {
                    result = .failure(AppError.unauthenticated)
                }
            } catch {
                result = .failure(error)
            }
            await self?.finishRefresh(result, flightID: flightID)
        }
        flight.task = task
        refreshFlight = flight
    }

    private func finishRefresh(
        _ result: Result<VerifiedSession, Error>,
        flightID: UUID
    ) async {
        guard let flight = refreshFlight, flight.id == flightID else { return }
        refreshFlight = nil

        guard flight.generation == sessionGeneration,
              let currentIdentity,
              currentIdentity.subject == flight.identity.subject else {
            resumeRefreshWaiters(flight.waiters, with: .failure(CancellationError()))
            return
        }

        switch result {
        case .success(let candidate):
            guard candidate.identity.subject == flight.identity.subject,
                  candidate.identity.source == flight.identity.source else {
                await failRefreshClosed(
                    flight,
                    error: AppError.unauthenticated
                )
                return
            }
            do {
                try tokenStore.save(candidate.tokens)
                guard flight.generation == sessionGeneration else {
                    resumeRefreshWaiters(flight.waiters, with: .failure(CancellationError()))
                    return
                }
                noteVerified(candidate)
                if case .reconnecting = authState {
                    authState = .signedIn(flight.identity)
                }
                resumeRefreshWaiters(flight.waiters, with: .success(candidate.tokens))
            } catch {
                await failRefreshClosed(flight, error: error)
            }
        case .failure(let error):
            if Self.isUnrecoverableAuthFailure(error) {
                await failRefreshClosed(flight, error: error)
            } else {
                resumeRefreshWaiters(flight.waiters, with: .failure(error))
            }
        }
    }

    private func failRefreshClosed(_ flight: RefreshFlight, error: Error) async {
        recordSessionExpiry(after: error)
        if let authService {
            await failClosed(generation: flight.generation, using: authService)
        } else {
            transitionToSignedOut(clearMirror: true)
        }
        resumeRefreshWaiters(flight.waiters, with: .failure(error))
    }

    private static func isUnrecoverableAuthFailure(_ error: Error) -> Bool {
        (error as? AppError)?.isAuthenticationFailure == true
    }

    private func cancelRefreshWaiter(_ waiterID: UUID) {
        guard var flight = refreshFlight,
              let continuation = flight.waiters.removeValue(forKey: waiterID) else {
            return
        }
        continuation.resume(throwing: CancellationError())
        if flight.waiters.isEmpty {
            refreshFlight = nil
            flight.task?.cancel()
        } else {
            refreshFlight = flight
        }
    }

    private func invalidateRefreshFlight(with error: Error) {
        guard let flight = refreshFlight else { return }
        refreshFlight = nil
        flight.task?.cancel()
        resumeRefreshWaiters(flight.waiters, with: .failure(error))
    }

    private func resumeRefreshWaiters(
        _ waiters: [UUID: CheckedContinuation<StoredTokens, Error>],
        with result: Result<StoredTokens, Error>
    ) {
        for continuation in waiters.values {
            continuation.resume(with: result)
        }
    }

    var refreshWaiterCount: Int { refreshFlight?.waiters.count ?? 0 }

    #if DEBUG
    private func establishHermeticUITestSession() {
        _ = beginNewGeneration()
        currentIdentity = Self.hermeticUITestIdentity
        authState = .signedIn(Self.hermeticUITestIdentity)
    }
    #endif
}
