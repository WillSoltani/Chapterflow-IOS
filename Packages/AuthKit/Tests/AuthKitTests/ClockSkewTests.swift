import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// SKEW (CR2-networking-auth-core-05), red-team O.
///
/// Token freshness used to be judged by the raw device clock
/// (`AuthService.verify` `tokenExpiry > Date()`, and
/// `StoredTokens.isNearlyExpired()` in `validToken`). With the device clock
/// two hours AHEAD of Cognito, a token Cognito minted a moment ago already
/// looks an hour expired, so every sign-in failed as "You're signed out".
/// Invariant 17: the skew is measured from the JWT `iat` of a token Cognito
/// just minted; with the device clock at +2 h or -2 h, sign-in and restoration
/// accept that token, 10 sequential `validToken()` calls cause at most one
/// Cognito refresh, and nothing signs the user out because of skew alone.
@Suite("Clock skew")
@MainActor
struct ClockSkewTests {
    /// Device clock minus server clock, in seconds: `+7_200` is a device two
    /// hours AHEAD of Cognito, `-7_200` two hours BEHIND.
    nonisolated static let deviceClockErrors: [TimeInterval] = [7_200, -7_200]

    private func mintedTokens(deviceAhead: TimeInterval, marker: String) -> StoredTokens {
        makeSessionTokens(subject: subjectA, marker: marker, clockOffset: -deviceAhead)
    }

    @Test("email sign-in accepts a token Cognito just minted", arguments: deviceClockErrors)
    func signInAcceptsFreshlyMintedToken(deviceAhead: TimeInterval) async throws {
        let minted = mintedTokens(deviceAhead: deviceAhead, marker: "signin")
        let store = InMemoryTokenStore()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: minted),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        try await session.signIn(username: "reader@example.com", password: "password")

        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(try store.load() == minted)
    }

    @Test(
        "10 sequential validToken() calls within one token lifetime cause at most one Cognito refresh",
        arguments: deviceClockErrors
    )
    func sequentialTokenAcquisitionsRefreshAtMostOnce(deviceAhead: TimeInterval) async throws {
        let minted = mintedTokens(deviceAhead: deviceAhead, marker: "signin")
        let store = InMemoryTokenStore()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: minted),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))
        try await session.signIn(username: "reader@example.com", password: "password")

        for _ in 0..<10 {
            let token = try await session.validToken()
            #expect(token == minted.idToken)
        }

        #expect(await client.refreshCallCount <= 1)
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(await client.signOutCallCount == 0)
    }

    @Test("restoration accepts a token Cognito just minted", arguments: deviceClockErrors)
    func restorationAcceptsFreshlyMintedToken(deviceAhead: TimeInterval) async throws {
        let minted = mintedTokens(deviceAhead: deviceAhead, marker: "restore")
        let store = InMemoryTokenStore()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: minted),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        await session.restoreSession()

        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(try store.load() == minted)
        #expect(await client.signOutCallCount == 0)
    }

    /// Red-team O6: the offline mirror-token fallback judges expiry on
    /// Cognito's clock. With the device two hours AHEAD, a token Cognito says
    /// has 120 s left looks two hours expired on the raw device clock; when the
    /// refresh fails offline, `validToken()` must still return that unexpired
    /// mirror token and keep the session signed in, never throw `.offline`.
    @Test("offline refresh under a +2 h device clock returns the mirror token Cognito still considers valid")
    func offlineRefreshUnderSkewReturnsUnexpiredMirrorToken() async throws {
        let minted = makeSessionTokens(subject: subjectA, expiresIn: 120, marker: "skew-offline", clockOffset: -7_200)
        #expect(minted.isExpired(), "precondition: the raw device clock already calls this token expired")
        let store = InMemoryTokenStore()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: minted),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))
        try await session.signIn(username: "reader@example.com", password: "password")
        await client.failRefreshes(with: amplifyOfflineTokensError())
        let refreshesBefore = await client.refreshCallCount

        let token = try await session.validToken()

        #expect(token == minted.idToken)
        #expect(await client.refreshCallCount > refreshesBefore, "the offline refresh path was exercised")
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(await client.signOutCallCount == 0)
    }
}
