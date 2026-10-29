import CoreKit
import Foundation
import Networking
import Persistence
import Testing
@testable import AuthKit

/// RECONNECT (CR2-networking-auth-core-08), the `SessionManager` side of the
/// `TokenProviding` success signal `APIClient` sends on a 2xx to an
/// auth-required request: it counts only for the account the accepted token
/// names (W4-SESSION-NETWORK Invariant 18).
@Suite("Authenticated success signal")
@MainActor
struct AuthenticatedSuccessSignalTests {
    @Test("A's accepted token leaves reconnecting for A; B's accepted token does not")
    func acceptedTokenExitsReconnectingForItsOwnAccountOnly() async throws {
        let identity = try makeIdentity(subjectA)
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeSessionTokens()),
            refresher: StubTokenRefresher(),
            testIdentity: identity
        )
        let provider: any TokenProviding = session
        await session.reportSessionError(.verifierUnavailable, forAccountID: subjectA)
        #expect(session.authState == .reconnecting)

        await provider.authenticatedRequestSucceeded(with: makeIDToken(subject: subjectB))
        #expect(session.authState == .reconnecting, "a late success for another account changes nothing")

        await provider.authenticatedRequestSucceeded(with: "not-a-jwt")
        #expect(session.authState == .reconnecting)

        await provider.authenticatedRequestSucceeded(with: makeIDToken(subject: subjectA))
        #expect(session.authState == .signedIn(identity))
    }

    @Test("A's accepted token verifies a local-evidence session for A; B's does not")
    func acceptedTokenVerifiesLocalEvidenceForItsOwnAccountOnly() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: 1_800, marker: "mirror")
        let store = InMemoryTokenStore(tokens: mirror)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: mirror),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.failFetches(with: amplifyOfflineTokensError())
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))
        await session.restoreSession()
        try #require(session.isRestoredFromLocalEvidence)
        let provider: any TokenProviding = session

        await provider.authenticatedRequestSucceeded(with: makeIDToken(subject: subjectB))
        #expect(session.isRestoredFromLocalEvidence)

        await provider.authenticatedRequestSucceeded(with: mirror.idToken)
        #expect(!session.isRestoredFromLocalEvidence)
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
    }

    @Test("the token-bound refresh is SessionManager's own, not the protocol's unbound default")
    func tokenBoundRefreshIsTheWitness() async throws {
        let rejected = makeSessionTokens(subject: subjectA, expiresIn: 3_000, marker: "rejected")
        let newer = makeSessionTokens(subject: subjectA, expiresIn: 3_600, marker: "newer")
        let store = InMemoryTokenStore(tokens: newer)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: newer),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(
            authService: AuthService(config: makeAuthConfig(), tokenStore: store, sessionClient: client),
            testIdentity: try makeIdentity(subjectA)
        )
        let provider: any TokenProviding = session

        // The mirror already holds a newer token than the rejected one: no Cognito refresh.
        let replayToken = try await provider.refresh(replacing: rejected.idToken)

        #expect(replayToken == newer.idToken)
        #expect(await client.refreshCallCount == 0)
    }
}
