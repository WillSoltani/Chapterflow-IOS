import CoreKit
import Foundation
import Networking
import Persistence

extension SessionManager {
    public func currentIdToken() -> String? {
        #if DEBUG
        if currentIdentity == Self.hermeticUITestIdentity,
           Self.isHermeticUITestBypass(environment: ProcessInfo.processInfo.environment) {
            return Self.uitestFakeIDToken
        }
        #endif
        guard let currentIdentity else { return nil }
        // Synchronous getter invoked during SwiftUI body evaluation: it MUST be
        // side-effect-free. Mutating the @Observable degrade state here would be
        // undefined behavior on a degrade<->healthy transition during view
        // update. Corrupt/unreadable state returns nil WITHOUT recording; the
        // typed degrade transition is recorded only on the async validToken()
        // path, which is off the render path.
        switch tokenStore.inspectHealth() {
        case .degradedReadOnly:
            return nil
        case .healthy(hasSession: false):
            return nil
        case .healthy(hasSession: true):
            guard let tokens = try? tokenStore.load(),
                  UserProfile.from(idToken: tokens.idToken)?.sub == currentIdentity.subject else {
                return nil
            }
            return tokens.idToken
        }
    }

    public func validToken() async throws -> String? {
        try await validToken(expectedAccountID: nil)
    }

    private func validToken(expectedAccountID: String?) async throws -> String? {
        #if DEBUG
        if currentIdentity == Self.hermeticUITestIdentity,
           expectedAccountID == nil || expectedAccountID == Self.hermeticUITestIdentity.subject,
           Self.isHermeticUITestBypass(environment: ProcessInfo.processInfo.environment) {
            return Self.uitestFakeIDToken
        }
        #endif

        guard let identity = currentIdentity else { return nil }
        guard expectedAccountID == nil || identity.subject == expectedAccountID else {
            throw AppError.unauthenticated
        }
        // Probe the mirror before any network refresh. Corrupt/unreadable local
        // auth state must degrade read-only with a typed reason — never a silent
        // refresh (which would mask the corruption) and never an automatic reset
        // (destructive reset is consent-gated via resetLocalAuthState(consent:)).
        switch tokenStore.inspectHealth() {
        case .degradedReadOnly(let reason):
            degradeToReadOnly(reason)
            throw LocalAuthDegraded(reason: reason)
        case .healthy(hasSession: false):
            return try await performRefresh(expectedAccountID: expectedAccountID).idToken
        case .healthy(hasSession: true):
            break
        }
        guard let tokens = try tokenStore.load() else {
            return try await performRefresh(expectedAccountID: expectedAccountID).idToken
        }
        guard UserProfile.from(idToken: tokens.idToken)?.sub == identity.subject else {
            await signOut()
            throw AppError.unauthenticated
        }
        clearLocalAuthDegrade()
        if tokens.isNearlyExpired() {
            return try await performRefresh(expectedAccountID: expectedAccountID).idToken
        }
        return tokens.idToken
    }

    /// Returns a token only when the immutable account scope still matches the
    /// authoritative session at the instant token acquisition begins.
    ///
    /// Account-scoped API clients use this overload so a request authorized for
    /// account A cannot enter the ordinary mutable token path after account B
    /// has become current.
    public func validToken(forAccountID accountID: String) async throws -> String? {
        try await validToken(expectedAccountID: accountID)
    }

    public func refresh() async throws {
        _ = try await performRefresh(expectedAccountID: nil)
    }

    /// Refreshes only while the expected immutable account remains current.
    public func refresh(forAccountID accountID: String) async throws {
        _ = try await performRefresh(expectedAccountID: accountID)
    }

    /// Starts step-up only for the expected immutable account.
    public func stepUp(forAccountID accountID: String) async throws {
        try await stepUp(expectedAccountID: accountID)
    }

    // MARK: - Local auth-state corruption policy (READ_ONLY_DEGRADE_CONSENTED_RESET)

    /// Records a read-only degrade with a typed reason without mutating the
    /// stored mirror. Idempotent for a repeated reason.
    func degradeToReadOnly(_ reason: LocalAuthDegradeReason) {
        if localAuthDegrade != reason { localAuthDegrade = reason }
    }

    /// Clears the read-only degrade once a healthy mirror is observed again.
    func clearLocalAuthDegrade() {
        if localAuthDegrade != nil { localAuthDegrade = nil }
    }

    /// The only destructive recovery from a corrupt/unreadable local auth
    /// mirror. Requires explicit user consent; a non-granted consent is a no-op
    /// that leaves the corrupt bytes in place. On a granted reset the mirror is
    /// cleared and the session transitions to signed-out.
    ///
    /// - Returns: `true` when the corrupt state was cleared, `false` when
    ///   consent was withheld.
    @discardableResult
    public func resetLocalAuthState(consent: LocalResetConsent) throws -> Bool {
        let cleared = try tokenStore.resetWithConsent(consent)
        guard cleared else { return false }
        localAuthDegrade = nil
        // The mirror was just cleared by resetWithConsent — don't double-delete.
        transitionToSignedOut(clearMirror: false)
        return true
    }
}

/// Thrown by token acquisition when the local auth mirror is corrupt or
/// unreadable and the session has degraded to read-only. Callers must not treat
/// this as an ordinary auth failure: it never triggers a refresh, sign-out, or
/// automatic reset. Destructive recovery is consent-gated via
/// ``SessionManager/resetLocalAuthState(consent:)``.
public struct LocalAuthDegraded: Error, Sendable, Equatable {
    public let reason: LocalAuthDegradeReason
    public init(reason: LocalAuthDegradeReason) {
        self.reason = reason
    }
}

extension SessionManager: TokenRefreshing, TokenProviding {}
