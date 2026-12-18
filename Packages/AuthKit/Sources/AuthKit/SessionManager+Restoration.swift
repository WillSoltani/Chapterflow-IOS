@preconcurrency import Amplify
import CoreKit
import Foundation
import Persistence

/// Where launch-time session restoration stands (DEADLINE, Invariant 6).
///
/// `AuthState` is unchanged by this package: while restoration runs, and in
/// the retry state, `authState` is `.unknown` and this status says which. The
/// shell renders `.retryAvailable` in place of the launch spinner.
public enum SessionRestorationStatus: Sendable, Equatable {
    /// No restoration is pending (it settled, or never started).
    case idle
    /// A restoration is in flight, inside ``SessionManager/restoreDeadline``.
    case restoring
    /// The sign-in service could not be reached and there was no usable local
    /// evidence (or the deadline passed first). Nothing was signed out;
    /// ``SessionManager/retryRestoration()`` re-runs restoration.
    case retryAvailable
}

// Offline restoration from local evidence (OFFLINE-RESTORE, Invariants 2-4)
// and the restore deadline (DEADLINE, Invariant 6).
extension SessionManager {
    /// The longest launch may wait on a restoration before resolving to local
    /// evidence or the retry state. One constant, on ``sessionClock``.
    static let restoreDeadline: Duration = .seconds(10)

    public var restorationStatus: SessionRestorationStatus {
        guard authState == .unknown, currentIdentity == nil, !isSigningOut else { return .idle }
        return restorationPhase
    }

    /// `true` while the signed-in session was restored from local evidence
    /// (Amplify's local user and the token mirror agreed, but Cognito could
    /// not be reached) and nothing has verified it yet. It clears on the first
    /// successful refresh or authenticated response for this account.
    public var isRestoredFromLocalEvidence: Bool {
        guard let subject = unverifiedLocalEvidenceSubject else { return false }
        return currentIdentity?.subject == subject
    }

    /// **Try again** from the retry state: starts exactly one restoration per
    /// call. Returns `false`, and starts nothing, outside the retry state.
    @discardableResult
    public func retryRestoration() -> Bool {
        guard restorationStatus == .retryAvailable, currentIdentity == nil, let authService else {
            return false
        }
        _ = startRestoration(using: authService)
        return true
    }

    /// Arms the restore deadline for `generation`. The deadline neither
    /// cancels the restoration nor takes a new generation, so a late result
    /// is still admissible while its generation is current.
    func restorationDidStart(generation: UInt64, using service: AuthService) {
        unverifiedLocalEvidenceSubject = nil
        restorationPhase = .restoring
        restorationDeadlineTask?.cancel()
        let clock = sessionClock
        restorationDeadlineTask = Task { [weak self] in
            do {
                try await sessionClockSleep(clock, for: Self.restoreDeadline)
            } catch {
                return
            }
            await self?.restorationDeadlineElapsed(generation: generation, using: service)
        }
    }

    /// A verified restoration commits — unless a local-evidence session for a
    /// DIFFERENT subject is already showing, which fails closed.
    func applyRestoredSession(
        _ candidate: VerifiedSession,
        generation: UInt64,
        using service: AuthService
    ) async {
        if let currentIdentity, currentIdentity.subject != candidate.identity.subject {
            await failClosed(generation: generation, using: service)
            return
        }
        do {
            try commit(candidate, generation: generation)
        } catch {
            await failClosed(generation: generation, using: service)
        }
    }

    /// Only a genuine auth failure signs out. A transient one resolves from
    /// local evidence — unless the deadline already resolved this restoration,
    /// in which case a late transient result changes nothing.
    func handleRestorationFailure(_ error: Error, generation: UInt64, using service: AuthService) async {
        switch SessionFailureClass(classifying: error) {
        case .genuineAuth:
            await failClosed(generation: generation, using: service)
        case .transient, .localDegrade:
            guard currentIdentity == nil, restorationPhase == .restoring else { return }
            await resolveFromLocalEvidence(generation: generation, using: service)
        }
    }

    /// Records that a candidate came from Cognito: it is verified, settles
    /// restoration, and carries the skew measured from a fresh mint.
    func noteVerified(_ candidate: VerifiedSession) {
        unverifiedLocalEvidenceSubject = nil
        restorationPhase = .idle
        if let measured = candidate.measuredFreshness { tokenFreshness = measured }
    }

    private func restorationDeadlineElapsed(generation: UInt64, using service: AuthService) async {
        guard generation == sessionGeneration, restorationPhase == .restoring,
              currentIdentity == nil, !isSigningOut else { return }
        await resolveFromLocalEvidence(generation: generation, using: service)
    }

    /// Invariant 3: Amplify's local store answers `currentUser()` without the
    /// network. When it names the same subject as the token mirror, the
    /// session is that subject's, restored from local evidence: the mirror
    /// bytes and Amplify's credentials are untouched and Amplify `signOut` is
    /// never called. Disagreeing evidence fails closed as before; no usable
    /// evidence is the retry state, never a sign-out.
    private func resolveFromLocalEvidence(generation: UInt64, using service: AuthService) async {
        let evidence = await service.localSignedInUser()
        guard generation == sessionGeneration, currentIdentity == nil, !isSigningOut else { return }
        let localUser: CognitoUserSnapshot
        switch evidence {
        case .signedOut:
            await failClosed(generation: generation, using: service)
            return
        case .unavailable:
            restorationPhase = .retryAvailable
            return
        case .user(let user):
            localUser = user
        }
        guard case .healthy(hasSession: true) = tokenStore.inspectHealth(),
              let mirror = try? tokenStore.load(),
              let profile = UserProfile.from(idToken: mirror.idToken) else {
            restorationPhase = .retryAvailable
            return
        }
        guard profile.sub == localUser.userId,
              let identity = SessionIdentity(
                  subject: localUser.userId,
                  username: localUser.username,
                  email: localUser.email ?? (profile.email.isEmpty ? nil : profile.email),
                  source: .cognitoUserPool
              ) else {
            await failClosed(generation: generation, using: service)
            return
        }
        restorationPhase = .idle
        unverifiedLocalEvidenceSubject = identity.subject
        currentIdentity = identity
        authState = .signedIn(identity)
    }
}

// The token-acquisition deadline (DEADLINE, CR2-networking-auth-core-07,
// W4-SESSION-NETWORK Invariant 7).
extension SessionManager {
    /// The longest one refresh waiter waits on the shared flight. One
    /// constant, on ``sessionClock``, below the endpoint's 30 s overall
    /// deadline (`Endpoint+Reliability.swift:63`), so a token acquisition
    /// inside an API request always ends first.
    static let tokenAcquisitionDeadline: Duration = .seconds(15)

    /// Arms `waiterID`'s deadline. The caller cancels the returned task once
    /// the waiter has its answer.
    func armTokenAcquisitionDeadline(for waiterID: UUID) -> Task<Void, Never> {
        let clock = sessionClock
        return Task { [weak self] in
            do {
                try await sessionClockSleep(clock, for: Self.tokenAcquisitionDeadline)
            } catch {
                return
            }
            self?.expireRefreshWaiter(waiterID)
        }
    }

    /// Releases ONE waiter with `AppError.offline` and leaves the shared flight
    /// running, even with no waiter left — unlike `cancelRefreshWaiter`, which
    /// cancels the flight when its last waiter leaves. A late success still
    /// lands in `finishRefresh`, which saves the tokens exactly once.
    func expireRefreshWaiter(_ waiterID: UUID) {
        guard var flight = refreshFlight,
              let continuation = flight.waiters.removeValue(forKey: waiterID) else {
            return
        }
        refreshFlight = flight
        continuation.resume(throwing: AppError.offline)
    }
}

/// Sleeps for `duration` on `clock` (an injected test clock or the system's).
func sessionClockSleep(_ clock: some Clock<Duration>, for duration: Duration) async throws {
    try await clock.sleep(until: clock.now.advanced(by: duration), tolerance: nil)
}

/// What Amplify's LOCAL store says about the signed-in user, read without the
/// network (`Amplify.Auth.getCurrentUser()` answers from the credential store).
enum LocalSignedInUser: Sendable, Equatable {
    /// Amplify holds a signed-in user.
    case user(CognitoUserSnapshot)
    /// Amplify holds no signed-in user: a genuine signed-out answer.
    case signedOut
    /// The local store could not answer: no usable evidence either way.
    case unavailable
}

extension AuthService {
    /// Local evidence for offline restoration (OFFLINE-RESTORE, Invariant 3).
    /// Never touches the network, the token mirror or Amplify's credentials.
    func localSignedInUser() async -> LocalSignedInUser {
        do {
            return .user(try await sessionClient.currentUser())
        } catch let error as AuthError {
            if case .signedOut = error { return .signedOut }
            return .unavailable
        } catch {
            return .unavailable
        }
    }
}
