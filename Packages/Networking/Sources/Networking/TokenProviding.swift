import Foundation
import CoreKit

/// The authentication hook the ``APIClient`` uses to obtain and refresh the
/// Cognito `id_token`.
///
/// `Networking` owns only this protocol; the concrete implementation
/// (Keychain-backed token store + Cognito refresh) lives in `AuthKit` and is
/// injected into the client. This keeps the networking layer free of any
/// auth-provider specifics and trivially testable with a fake.
public protocol TokenProviding: Sendable {
    /// Returns the current, presumed-valid `id_token`, or `nil` if the user is
    /// not authenticated. The client injects it as `Authorization: Bearer <token>`.
    func validToken() async throws -> String?

    /// Forces a token refresh (e.g. after the server rejects the current token
    /// with `401 unauthenticated`). After this returns, `validToken()` should
    /// yield the newly minted token.
    func refresh() async throws

    /// Performs step-up authentication when the server returns `reauth_required`.
    ///
    /// The `APIClient` suspends the in-flight request here until the provider
    /// signals completion or cancellation. On success the client retries the
    /// original request transparently; on failure it throws `.unauthenticated`.
    func stepUp() async throws

    /// Called when the client encounters a persistent non-recoverable session
    /// error (e.g. the Cognito verifier is unavailable after all retries).
    /// The provider can update app-wide state without interrupting the session.
    func reportSessionError(_ error: AppError) async

    /// Refreshes on behalf of a request the server rejected with `401` while it
    /// carried `rejectedToken`, and returns the token to replay with (STAGGER,
    /// W4-SESSION-NETWORK Invariant 13).
    ///
    /// A provider that can tell tokens apart skips the refresh when it already
    /// holds a newer token than `rejectedToken` (an earlier refresh replaced it),
    /// so staggered 401s for one token cause one refresh. A forwarding wrapper
    /// must forward this, or it silently falls back to the unbound default below.
    @discardableResult
    func refresh(replacing rejectedToken: String) async throws -> String

    /// The server accepted `token` on an auth-required request (a 2xx). A
    /// provider uses it to leave a degraded state ("Reconnecting…", a session
    /// restored from local evidence) for the account that token belongs to
    /// (RECONNECT, Invariant 18). A forwarding wrapper must forward it.
    func authenticatedRequestSucceeded(with token: String) async

    /// The server refused an auth-required request from this provider's account
    /// with `403 account_deleted` (`_lib/account-guard.ts:119-125`): the account
    /// was deleted on the web or by an admin (REMOTE-DELETE, CL-026).
    ///
    /// Emitted BESIDE the thrown error, which stays
    /// `.server(code: "account_deleted", …, refusal: .forbidden)` so a surface
    /// that reads it keeps working and no exhaustive `AppError` switch changes.
    /// A generic 403 never emits it. A forwarding wrapper must forward it, bound
    /// to the account its requests carry, or a deleted account stays signed in.
    func accountDeletedByServer() async
}

public extension TokenProviding {
    /// Unbound fallback: refreshes unconditionally, then returns the provider's token.
    @discardableResult
    func refresh(replacing rejectedToken: String) async throws -> String {
        try await refresh()
        guard let token = try await validToken() else { throw AppError.unauthenticated }
        return token
    }

    /// No-op fallback for providers with no degraded state to leave.
    func authenticatedRequestSucceeded(with token: String) async {}

    /// No-op fallback for providers with no session to end.
    func accountDeletedByServer() async {}
}

extension AppError {
    /// The account-guard refusal for a deleted account, and nothing else: a
    /// generic 403 is `.forbidden` and never matches.
    var isAccountDeletedRefusal: Bool {
        guard case let .server(code, _, _, refusal) = self else { return false }
        return refusal == .forbidden && code == AppError.ForbiddenReason.accountDeleted.rawValue
    }
}
