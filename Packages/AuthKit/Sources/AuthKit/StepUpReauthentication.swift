import CoreKit
import Foundation
import Persistence

// In-session step-up (STEPUP, CL-092, OD-13). A `reauth_required` on delete or
// export parks its request on a waiter; the reader re-authenticates the SAME
// account in place (a password for an email account, the provider's hosted UI
// for a federated one), and the waiters resume only for a fresh authentication
// of that account in the same session generation.

// MARK: - Vocabulary

/// How the reader proves who they are, read from the session's own verified
/// token (`identities` / the `cognito:username` prefix), never from a choice
/// the reader makes (invariant 11).
public enum StepUpMethod: Sendable, Equatable {
    /// An email account re-enters its password.
    case password(email: String)
    /// A federated account goes back through its own provider's hosted UI.
    case provider(AuthProvider)
    /// The session cannot re-authenticate in place: its token names a provider
    /// this build does not offer, or carries no email to sign in with. Only
    /// signing out and in again works.
    case unavailable
}

/// Where a step-up's form is drawn.
public enum StepUpPresentation: Sendable, Equatable {
    /// The app's Reauth sheet over the shell.
    case sheet
    /// The surface that asked, in place. A surface that is itself a sheet (the
    /// delete sheet) cannot have the app's Reauth sheet presented over it.
    case inline
}

/// What the current step-up attempt is doing.
public enum StepUpAttemptState: Sendable, Equatable {
    case idle
    case verifying
    /// The attempt stopped before anything was consumed: the session is
    /// intact and the reader may try again or cancel.
    case failed(String)
}

/// The credential a step-up re-authenticates with.
enum StepUpCredential: Sendable {
    case password(username: String, password: String)
    case provider(AuthProvider)
}

/// What a surface that is already presented needs to host the step-up for
/// its own account in place (the delete sheet; see ``StepUpPresentation``).
public struct AccountStepUp: Sendable, Equatable {
    public let session: SessionManager
    public let accountID: String

    public init(session: SessionManager, accountID: String) {
        self.session = session
        self.accountID = accountID
    }

    /// Returns once a fresh re-authentication of this account succeeded in
    /// this session. Throws `AppError.reauthRequired` when the reader cancels
    /// or the waiter's deadline passes, and `AppError.unauthenticated` when
    /// the session ended instead.
    @MainActor
    public func confirmIdentity() async throws {
        try await session.stepUp(forAccountID: accountID, presentation: .inline)
    }

    /// The hosting surface went away (invariant 14: dismissal resolves the
    /// waiter). Its waiter fails with `reauth_required` and replays nothing;
    /// a waiter another surface hosts is left alone.
    @MainActor
    public func cancel() {
        session.cancelInlineStepUp(forAccountID: accountID)
    }

    public static func == (lhs: AccountStepUp, rhs: AccountStepUp) -> Bool {
        lhs.session === rhs.session && lhs.accountID == rhs.accountID
    }
}

// MARK: - Waiters

extension SessionManager {
    public func stepUp() async throws {
        try await stepUp(expectedAccountID: nil)
    }

    /// Starts step-up for `accountID`, drawn where `presentation` says.
    public func stepUp(forAccountID accountID: String, presentation: StepUpPresentation) async throws {
        try await stepUp(expectedAccountID: accountID, presentation: presentation)
    }

    func stepUp(expectedAccountID: String?, presentation: StepUpPresentation = .sheet) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                registerStepUpWaiter(
                    waiterID,
                    expectedAccountID: expectedAccountID,
                    presentation: presentation,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelStepUpWaiter(waiterID)
            }
        }
    }

    private func registerStepUpWaiter(
        _ waiterID: UUID,
        expectedAccountID: String?,
        presentation: StepUpPresentation,
        continuation: CheckedContinuation<Void, Error>
    ) {
        guard !Task.isCancelled, let identity = currentIdentity,
              expectedAccountID == nil || identity.subject == expectedAccountID else {
            continuation.resume(throwing: Task.isCancelled ? CancellationError() : AppError.unauthenticated)
            return
        }
        switch authState {
        case .signedIn, .reauthRequired:
            pruneStepUpBookkeeping()
            if case .signedIn = authState { stepUpAttempt = .idle }
            stepUpWaiters[waiterID] = StepUpWaiter(
                generation: sessionGeneration,
                identity: identity,
                continuation: continuation
            )
            if presentation == .inline { inlineStepUpWaiterIDs.insert(waiterID) }
            stepUpDeadlines[waiterID] = armStepUpDeadline(for: waiterID)
            authState = .reauthRequired
        case .unknown, .signedOut, .reconnecting:
            continuation.resume(throwing: AppError.unauthenticated)
        }
    }

    /// The generation-bound resume. Reached in production only from
    /// `runStepUpAttempt` (below), after a fresh re-authentication of the
    /// same subject in the same generation; never from a view.
    ///
    /// `presentation` is the surface the reader confirmed on. A waiter a
    /// surface hosts in place (the delete sheet) resumes only for a
    /// confirmation on that surface: confirmed on the app's Reauth sheet, the
    /// reader never confirmed the action that surface asked about, so its
    /// waiter fails with `reauth_required` and replays nothing (invariant 13).
    func stepUpCompleted(confirmedOn presentation: StepUpPresentation = .sheet) {
        guard case .reauthRequired = authState,
              let identity = currentIdentity,
              !stepUpWaiters.isEmpty,
              stepUpWaiters.values.allSatisfy({
                  $0.generation == sessionGeneration && $0.identity == identity
              }) else {
            return
        }
        var waiters = stepUpWaiters
        var unconfirmed: [StepUpWaiter] = []
        if presentation == .sheet {
            for id in inlineStepUpWaiterIDs {
                if let waiter = waiters.removeValue(forKey: id) { unconfirmed.append(waiter) }
            }
        }
        stepUpWaiters.removeAll()
        pruneStepUpBookkeeping()
        authState = .signedIn(identity)
        for waiter in waiters.values { waiter.continuation.resume() }
        for waiter in unconfirmed { waiter.continuation.resume(throwing: AppError.reauthRequired) }
    }

    /// The surface hosting `accountID`'s in-place step-up went away. Its
    /// waiters fail with `reauth_required`, so nothing they parked is replayed
    /// by a later confirmation anywhere else. A waiter the app's sheet hosts
    /// stays. With no waiter left and no attempt running, the session is back
    /// to signed in: nothing was consumed.
    func cancelInlineStepUp(forAccountID accountID: String) {
        let ids = inlineStepUpWaiterIDs.filter { stepUpWaiters[$0]?.identity.subject == accountID }
        guard !ids.isEmpty else { return }
        let waiters = ids.compactMap { stepUpWaiters.removeValue(forKey: $0) }
        pruneStepUpBookkeeping()
        for waiter in waiters { waiter.continuation.resume(throwing: AppError.reauthRequired) }
        if stepUpWaiters.isEmpty, stepUpAttempt != .verifying,
           case .reauthRequired = authState,
           let currentIdentity {
            stepUpAttempt = .idle
            authState = .signedIn(currentIdentity)
        }
    }

    public func stepUpCancelled() async {
        await signOut()
    }

    private func cancelStepUpWaiter(_ waiterID: UUID) {
        guard let waiter = stepUpWaiters.removeValue(forKey: waiterID) else { return }
        pruneStepUpBookkeeping()
        waiter.continuation.resume(throwing: CancellationError())
        if stepUpWaiters.isEmpty, stepUpAttempt != .verifying,
           case .reauthRequired = authState,
           let currentIdentity {
            authState = .signedIn(currentIdentity)
        }
    }

    func failAllStepUpWaiters(with error: Error) {
        let waiters = stepUpWaiters
        stepUpWaiters.removeAll()
        pruneStepUpBookkeeping()
        stepUpAttempt = .idle
        stepUpAttemptPresentation = nil
        for waiter in waiters.values { waiter.continuation.resume(throwing: error) }
    }

    var stepUpWaiterCount: Int { stepUpWaiters.count }

    // MARK: Deadline (invariant 14: a waiter never waits forever)

    private func armStepUpDeadline(for waiterID: UUID) -> Task<Void, Never> {
        let clock = sessionClock
        let deadline = stepUpWaiterDeadline
        return Task { [weak self] in
            do {
                try await sessionClockSleep(clock, for: deadline)
            } catch {
                return
            }
            self?.expireStepUpWaiter(waiterID)
        }
    }

    /// Releases one waiter whose deadline passed, replaying nothing. With no
    /// attempt running and no waiter left, the session is back to signed in:
    /// nothing was consumed.
    private func expireStepUpWaiter(_ waiterID: UUID) {
        guard let waiter = stepUpWaiters.removeValue(forKey: waiterID) else { return }
        pruneStepUpBookkeeping()
        waiter.continuation.resume(throwing: AppError.reauthRequired)
        if stepUpWaiters.isEmpty, stepUpAttempt != .verifying,
           case .reauthRequired = authState,
           let currentIdentity {
            stepUpAttempt = .idle
            authState = .signedIn(currentIdentity)
        }
    }

    /// Drops the inline marks and deadlines of waiters that are gone.
    private func pruneStepUpBookkeeping() {
        let live = Set(stepUpWaiters.keys)
        inlineStepUpWaiterIDs.formIntersection(live)
        for (id, deadline) in stepUpDeadlines where !live.contains(id) {
            deadline.cancel()
            stepUpDeadlines[id] = nil
        }
    }
}

// MARK: - The re-authentication

extension SessionManager {
    /// Where the open step-up is drawn, or `nil` when none is open. The app's
    /// Reauth sheet shows only for `.sheet`; an `.inline` step-up is drawn by
    /// the surface that asked.
    public var stepUpPresentation: StepUpPresentation? {
        guard case .reauthRequired = authState else { return nil }
        guard !stepUpWaiters.isEmpty else { return stepUpAttemptPresentation }
        return stepUpWaiters.keys.allSatisfy(inlineStepUpWaiterIDs.contains) ? .inline : .sheet
    }

    /// How this session's account re-authenticates, read from its verified
    /// token in the mirror.
    public var stepUpMethod: StepUpMethod {
        guard let identity = currentIdentity, let authService,
              case .healthy(hasSession: true) = tokenStore.inspectHealth(),
              let tokens = try? tokenStore.load(),
              let claims = StepUpClaims(idToken: tokens.idToken),
              claims.subject == identity.subject else {
            return .unavailable
        }
        if let providerName = claims.federatedProviderName {
            guard let provider = AuthProvider(cognitoName: providerName),
                  authService.federatedSignIn.offers(provider) else {
                return .unavailable
            }
            return .provider(provider)
        }
        guard let email = claims.email ?? identity.email else { return .unavailable }
        return .password(email: email)
    }

    /// Re-authenticates an email account with its password, entered on
    /// `surface` (`nil`: wherever ``stepUpPresentation`` draws the step-up).
    public func reauthenticate(password: String, on surface: StepUpPresentation? = nil) async {
        guard case .password(let email) = stepUpMethod, !password.isEmpty else { return }
        await runStepUpAttempt(.password(username: email, password: password), on: surface)
    }

    /// Re-authenticates a federated account through its own provider, started
    /// from `surface` (`nil`: wherever ``stepUpPresentation`` draws it).
    public func reauthenticateWithProvider(on surface: StepUpPresentation? = nil) async {
        guard case .provider(let provider) = stepUpMethod else { return }
        await runStepUpAttempt(.provider(provider), on: surface)
    }

    /// The reader closed the step-up without confirming. Nothing was consumed,
    /// so the session stays signed in on the prior session, and every waiter
    /// fails with `reauth_required`: nothing is replayed.
    public func cancelStepUp() {
        guard stepUpAttempt != .verifying else { return }
        let waiters = stepUpWaiters
        stepUpWaiters.removeAll()
        pruneStepUpBookkeeping()
        stepUpAttempt = .idle
        for waiter in waiters.values { waiter.continuation.resume(throwing: AppError.reauthRequired) }
        if case .reauthRequired = authState, let currentIdentity {
            authState = .signedIn(currentIdentity)
        }
    }

    /// One step-up attempt. Nothing outside the flow sees `.signedOut` while
    /// it runs: the state stays `.reauthRequired` until it ends.
    private func runStepUpAttempt(_ credential: StepUpCredential, on surface: StepUpPresentation?) async {
        guard case .reauthRequired = authState, let identity = currentIdentity,
              let service = authService, signInFlight == nil, !isSigningOut,
              stepUpAttempt != .verifying, !stepUpWaiters.isEmpty,
              let confirmedOn = surface ?? stepUpPresentation else { return }
        let generation = sessionGeneration
        stepUpAttemptPresentation = confirmedOn
        stepUpAttempt = .verifying

        // 1. A forced refresh proves Cognito reachable and this session's
        //    refresh token alive, and measures the clock skew. It consumes
        //    nothing: an unreachable Cognito leaves the reader where they were.
        do {
            _ = try await performRefresh(expectedAccountID: identity.subject)
        } catch {
            // A genuine failure has already ended the session (EXPIRY).
            guard generation == sessionGeneration else { return }
            stepUpAttemptStopped(.failed(Self.unconsumedFailureMessage(for: error)))
            return
        }
        guard generation == sessionGeneration else { return }
        guard !stepUpWaiters.isEmpty else {
            // Every waiter left (deadline) while Cognito answered: nothing is
            // waiting for a re-authentication, so none is started.
            stepUpAttemptStopped(.idle)
            return
        }

        // 2. Amplify refuses a sign-in while one is active, so this leaves the
        //    session first, and its sign-out revokes the refresh token: from
        //    here the prior session is gone whatever happens (O2 Q1).
        let began = tokenFreshness.serverNow()
        let flightID = UUID()
        let task = Task { @MainActor [service] in try await service.reauthenticate(credential) }
        signInFlight = SignInFlight(id: flightID, generation: generation, task: task)
        let result = await task.result
        clearSignInFlight(flightID)

        guard generation == sessionGeneration else {
            if case .success(.some) = result { await releaseOrphanedProviderSession(service) }
            return
        }
        guard case .success(let candidate?) = result,
              candidate.identity.subject == identity.subject,
              candidate.identity.source == identity.source else {
            // A wrong password, a closed provider sheet, an unreachable Cognito
            // or a different account: the consumed session cannot be restored,
            // so it ends now with the session-expired notice, never nominally
            // signed in on a session that cannot refresh (invariant 14's
            // fallback). A different account is failed closed the same way and
            // nothing is replayed (invariant 12).
            await endConsumedStepUp(generation: generation, using: service)
            return
        }
        do {
            try tokenStore.save(candidate.tokens)
        } catch {
            await endConsumedStepUp(generation: generation, using: service)
            return
        }
        sessionRecords.mirrorDebt.settle()
        noteVerified(candidate)
        stepUpAttempt = .idle
        stepUpAttemptPresentation = nil
        // The same account, now on a session that refreshes. Only a genuine
        // authentication after this step-up began resumes the waiters, through
        // the generation-bound completion (invariant 12).
        if let authTime = jwtClaimDate("auth_time", in: candidate.tokens.idToken),
           authTime.timeIntervalSince1970 >= began.timeIntervalSince1970.rounded(.down) {
            stepUpCompleted(confirmedOn: confirmedOn)
        }
        pruneStepUpBookkeeping()
        if case .reauthRequired = authState {
            // Not fresh, or every waiter already left: the new session stands
            // and nothing is replayed.
            let waiters = stepUpWaiters
            stepUpWaiters.removeAll()
            pruneStepUpBookkeeping()
            for waiter in waiters.values { waiter.continuation.resume(throwing: AppError.reauthRequired) }
            authState = .signedIn(identity)
        }
    }

    /// Ends an attempt that consumed nothing: the session is unchanged.
    private func stepUpAttemptStopped(_ state: StepUpAttemptState) {
        stepUpAttemptPresentation = nil
        stepUpAttempt = state
        if stepUpWaiters.isEmpty, case .reauthRequired = authState, let currentIdentity {
            stepUpAttempt = .idle
            authState = .signedIn(currentIdentity)
        }
    }

    private func endConsumedStepUp(generation: UInt64, using service: AuthService) async {
        stepUpAttempt = .idle
        stepUpAttemptPresentation = nil
        sessionRecords.notices.recordSessionExpiredUnlessPending()
        await failClosed(generation: generation, using: service)
    }

    /// The attempt signed Amplify in after the session it served had already
    /// ended. Nothing may keep that provider session.
    private func releaseOrphanedProviderSession(_ service: AuthService) async {
        guard currentIdentity == nil, !isSigningOut, signInFlight == nil else { return }
        _ = await service.signOut()
    }

    private static func unconsumedFailureMessage(for error: Error) -> String {
        switch SessionFailureClass(classifying: error) {
        case .transient:
            String(localized: "We couldn't reach ChapterFlow, so nothing changed. Check your connection and try again.")
        case .genuineAuth, .localDegrade:
            String(localized: "We couldn't confirm it's you, so nothing changed. Try again.")
        }
    }
}

// MARK: - Amplify

extension AuthService {
    /// Proves a new session for a step-up. Amplify refuses a sign-in while one
    /// is active (`invalidState`), so this signs Amplify out first; that
    /// revokes the prior refresh token. Returns `nil` when the reader closed
    /// the provider's sheet.
    func reauthenticate(_ credential: StepUpCredential) async throws -> VerifiedSession? {
        guard await sessionClient.signOut() == .signedOutLocally else { throw AppError.authServiceFailure }
        switch credential {
        case let .password(username, password):
            return try await signIn(username: username, password: password)
        case let .provider(provider):
            return try await signIn(with: provider)
        }
    }
}

// MARK: - Token claims

/// The claims a step-up reads from a verified id token, unverified here: the
/// token was verified when it was committed to the mirror.
struct StepUpClaims: Equatable {
    let subject: String
    let email: String?
    /// The Cognito identity-provider name of a federated user
    /// (`SignInWithApple`, `Google`, or another name), `nil` for an email user.
    let federatedProviderName: String?

    init?(idToken: String) {
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let subject = claims["sub"] as? String, !subject.isEmpty else {
            return nil
        }
        self.subject = subject
        let email = (claims["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.email = (email?.isEmpty ?? true) ? nil : email
        if let identities = claims["identities"] as? [[String: Any]],
           let name = identities.first?["providerName"] as? String, !name.isEmpty {
            federatedProviderName = name
        } else if let username = claims["cognito:username"] as? String,
                  let separator = username.firstIndex(of: "_"),
                  AuthProvider.allCases.contains(where: { $0.cognitoName == username[..<separator] }) {
            federatedProviderName = String(username[..<separator])
        } else {
            federatedProviderName = nil
        }
    }
}
