import Foundation
import CoreKit

// The auth edge of every request (W4-SESSION-NETWORK): the token-bound 401
// refresh-and-replay for every method (WRITE401, STAGGER), the classification
// of token-acquisition failures (DEGRADED), and the authenticated-success
// signal (RECONNECT).
extension APIClient {
    /// The deployed `401` codes a fresh token can cure: `invalid_token`
    /// (`_lib/http.ts:260-269`) and `unauthenticated` (`_lib/http.ts:270`, and
    /// the hand-rolled `books/[bookId]/ask/route.ts:403`,
    /// `me/reflections/[bookId]/[chapterNumber]/feedback/route.ts:246`).
    /// `reauth_required` is not one: it needs step-up, which only a GET gets.
    static let refreshableUnauthorizedCodes: Set<String> = ["unauthenticated", "invalid_token"]

    /// WRITE401 (CR2-networking-auth-core-04, Invariant 9): one refresh, bound
    /// to the token the rejected request sent, then one replay of the same
    /// endpoint. The replay is rebuilt from the same `Endpoint`, so its URL,
    /// body and `Idempotency-Key` are the first attempt's; only the bearer is
    /// new. A second `401` finds `didRefreshToken` set and throws: there is
    /// never a third request.
    ///
    /// A GET keeps its earlier rule (any `.unauthenticated`). A write replays
    /// only on the two deployed codes above. That is safe because every write
    /// route the client sends authenticates first: the `401` comes from
    /// `requireUser()` (`_lib/account-guard.ts:73`) before any side effect (the
    /// per-family evidence is in the W4-SESSION-NETWORK report).
    /// `nil` = this failure is not one a refresh can cure.
    func authReplayState(
        after failure: APIClientRecoverableFailure,
        endpoint: Endpoint,
        failedAttempt: APIClientFailedHTTPAttempt,
        currentState: APIClientRetryState
    ) async throws -> APIClientRetryState? {
        guard case .unauthenticated = failure.error,
              endpoint.requiresAuth,
              !currentState.didRefreshToken else {
            return nil
        }
        if endpoint.method != .get {
            let envelope = try? JSONCoding.decoder.decode(APIErrorEnvelope.self, from: failure.data)
            guard let code = envelope?.error.code, Self.refreshableUnauthorizedCodes.contains(code) else {
                return nil
            }
        }
        var nextState = currentState
        nextState.didRefreshToken = true
        try await prepareRetry(
            .refreshToken(replacing: Self.bearerToken(of: failedAttempt.request)),
            failedAttempt: failedAttempt
        )
        return nextState
    }

    /// STAGGER (CR2-networking-auth-core-10, Invariant 13): the provider learns
    /// which token the server rejected, so a 401 for a token an earlier refresh
    /// already replaced costs no new refresh.
    func refresh(afterRejectionOf rejectedToken: String?) async throws {
        if let rejectedToken {
            try await tokenProvider.refresh(replacing: rejectedToken)
        } else {
            try await tokenProvider.refresh()
        }
    }

    /// DEGRADED (CL-010, Invariant 12): token acquisition either yields a token
    /// or `nil`, or throws an `AppError` or a cancellation as before. Anything
    /// else (`LocalAuthDegraded`, an unreadable mirror) becomes the typed
    /// `AppError.localAuthUnavailable`, never an unclassified error.
    func acquireToken() async throws -> String? {
        do {
            return try await tokenProvider.validToken()
        } catch let error as AppError {
            throw error
        } catch where error.isCancellation {
            throw error
        } catch {
            throw AppError.localAuthUnavailable
        }
    }

    /// RECONNECT (CR2-networking-auth-core-08, Invariant 18): a 2xx to an
    /// auth-required request proves the token it carried. Only that token is
    /// reported, so a late success for one account cannot vouch for another.
    func reportAuthenticatedSuccess(of request: URLRequest, endpoint: Endpoint, statusCode: Int) async {
        guard endpoint.requiresAuth,
              (200..<300).contains(statusCode),
              let token = Self.bearerToken(of: request) else {
            return
        }
        await tokenProvider.authenticatedRequestSucceeded(with: token)
    }

    /// The bearer token a built request carries, if any.
    static func bearerToken(of request: URLRequest) -> String? {
        let prefix = "Bearer "
        guard let value = request.value(forHTTPHeaderField: "Authorization"),
              value.hasPrefix(prefix) else {
            return nil
        }
        let token = String(value.dropFirst(prefix.count))
        return token.isEmpty ? nil : token
    }
}
