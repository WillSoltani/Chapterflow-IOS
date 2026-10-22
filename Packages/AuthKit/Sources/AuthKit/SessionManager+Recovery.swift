import CoreKit
import Foundation

// Session recovery signals. Moved verbatim out of SessionManager.swift (which
// sits at the 600-line lint limit) by W4-SESSION-NETWORK; the account-bound
// `markReconnected(forAccountID:)` is new.
extension SessionManager {
    // MARK: - Session recovery and mirror reads

    /// The app saw proof that the session works: leaves `.reconnecting` and
    /// clears the "restored from local evidence, not yet verified" fact.
    public func markReconnected() {
        if case .reconnecting = authState, let currentIdentity {
            authState = .signedIn(currentIdentity)
        }
        unverifiedLocalEvidenceSubject = nil
    }

    /// Applies an authenticated success only to the account whose request
    /// produced it (RECONNECT, OFFLINE-RESTORE Invariant 4): a 2xx to an
    /// auth-required request made with `accountID`'s token leaves
    /// `.reconnecting` and verifies a local-evidence session. A late success
    /// for another account changes nothing.
    public func markReconnected(forAccountID accountID: String) {
        guard currentIdentity?.subject == accountID else { return }
        markReconnected()
    }

    /// `TokenProviding`'s authenticated-success signal (RECONNECT, Invariant 18):
    /// the server accepted `token` on an auth-required request. It counts only
    /// for the account that token names, so a late success for account A never
    /// changes account B's state.
    public func authenticatedRequestSucceeded(with token: String) async {
        // Every authenticated 2xx lands here: decode the token only when there is a state to leave.
        guard authState == .reconnecting || isRestoredFromLocalEvidence,
              let subject = UserProfile.from(idToken: token)?.sub else { return }
        markReconnected(forAccountID: subject)
    }

    public func reportSessionError(_ error: AppError) async {
        if case .verifierUnavailable = error, case .signedIn = authState {
            authState = .reconnecting
        }
    }

    /// Applies a persistent session error only to the account whose request
    /// produced it. A stale A request cannot move B into reconnecting state.
    public func reportSessionError(_ error: AppError, forAccountID accountID: String) async {
        guard currentIdentity?.subject == accountID else { return }
        if case .verifierUnavailable = error, case .signedIn = authState {
            authState = .reconnecting
        }
    }
}
