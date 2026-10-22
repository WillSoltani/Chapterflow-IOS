@preconcurrency import Amplify
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// OFFLINE-RESTORE (CR2-networking-auth-core-01), red-team B and B-guard.
///
/// An offline cold launch reaches `SessionManager.restoreSession()` with
/// Amplify's local store still holding a signed-in user, but
/// `fetchAuthSession` cannot produce tokens: `getCognitoTokens()` fails with
/// `AuthError.service(…, AWSCognitoAuthError.network)`
/// (`AuthCognitoSignedInSessionHelper.makeOfflineSignedInSession`). Before this
/// package every restoration failure ran `failClosed`, which deleted the mirror
/// and called Amplify `signOut` — destroying the refresh token, so the reader
/// landed signed out. Only a GENUINE auth failure may do that (Invariant 2);
/// a transient one restores the same subject from local evidence (Invariant 3).
@Suite("Offline restoration")
@MainActor
struct OfflineRestorationTests {
    @Test(
        "offline cold launch with an expired id token restores the same subject, keeps the mirror bytes, and records zero Cognito signOut calls"
    )
    func offlineColdLaunchRestoresSameSubject() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        let store = InMemoryTokenStore(tokens: mirror)
        let amplifySession = CognitoSessionSnapshot(isSignedIn: true, tokens: mirror)
        let client = ScriptedCognitoSessionClient(
            session: amplifySession,
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.failFetches(with: amplifyOfflineTokensError())
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        await session.restoreSession()

        let identity = try makeIdentity(subjectA)
        #expect(session.authState == .signedIn(identity))
        #expect(session.currentIdentity == identity)
        #expect(try store.load() == mirror, "the mirror bytes must be untouched")
        #expect(await client.signOutCallCount == 0, "Amplify signOut destroys the refresh token")
        #expect(await client.fetchCallCount == 1)
    }

    @Test("a URLError transport failure on restore also restores from local evidence")
    func transportFailureRestoresFromLocalEvidence() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        let store = InMemoryTokenStore(tokens: mirror)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: mirror),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.failFetches(with: URLError(.notConnectedToInternet))
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        await session.restoreSession()

        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(try store.load() == mirror)
        #expect(await client.signOutCallCount == 0)
    }

    @Test("offline restore with no mirror never signs out")
    func offlineRestoreWithoutMirrorNeverSignsOut() async throws {
        let store = InMemoryTokenStore()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens()),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.failFetches(with: amplifyOfflineTokensError())
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        await session.restoreSession()

        #expect(session.authState != .signedOut, "no local evidence is not a sign-out")
        #expect(session.currentIdentity == nil, "no evidence, so no identity is invented")
        #expect(await client.signOutCallCount == 0)
    }

    // MARK: B-guard — must pass at the base and at HEAD

    @Test("restore that yields .sessionExpired signs out and clears the mirror")
    func sessionExpiredSignsOutAndClearsMirror() async throws {
        let store = InMemoryTokenStore(tokens: makeSessionTokens(subject: subjectA, expiresIn: -600))
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens()),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.failFetches(with: amplifySessionExpiredError())
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        await session.restoreSession()

        #expect(session.authState == .signedOut)
        #expect(session.currentIdentity == nil)
        #expect(try store.load() == nil)
        #expect(await client.signOutCallCount == 1)
    }

    @Test("mirror and Amplify subjects that disagree fail closed")
    func disagreeingSubjectsFailClosed() async throws {
        let store = InMemoryTokenStore(tokens: makeSessionTokens(subject: subjectB, expiresIn: -600))
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens()),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.failFetches(with: amplifyOfflineTokensError())
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        await session.restoreSession()

        #expect(session.authState == .signedOut)
        #expect(session.currentIdentity == nil)
        #expect(try store.load() == nil)
        #expect(await client.signOutCallCount == 1)
    }

    @Test("offline restore whose Amplify store has no signed-in user fails closed")
    func offlineRestoreWithoutAmplifyUserFailsClosed() async throws {
        let store = InMemoryTokenStore(tokens: makeSessionTokens(subject: subjectA, expiresIn: -600))
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens()),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.failFetches(with: amplifyOfflineTokensError())
        await client.failCurrentUser(with: AuthError.signedOut("No user", "Sign in", nil))
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        await session.restoreSession()

        #expect(session.authState == .signedOut, "a mirror alone can never authenticate")
        #expect(try store.load() == nil)
    }
}

/// OFFLINE-RESTORE (CR2-networking-auth-core-01), Invariant 4: a session
/// restored from local evidence is readable as "offline / not yet verified"
/// on `SessionManager` (`isRestoredFromLocalEvidence`; `AuthState` stays
/// `.signedIn`). It clears on the first successful refresh or authenticated
/// response for that account. The first token acquisition tries to verify it;
/// a genuine failure there signs out (Invariant 2), a transient one keeps the
/// session and never hands out an expired token.
@Suite("Local-evidence session")
@MainActor
struct LocalEvidenceSessionTests {
    private func restoreOffline(
        mirror: StoredTokens
    ) async throws -> SessionHarness<InMemoryTokenStore> {
        let store = InMemoryTokenStore(tokens: mirror)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: mirror),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.failFetches(with: amplifyOfflineTokensError())
        await client.failRefreshes(with: amplifyOfflineTokensError())
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))
        await session.restoreSession()
        try #require(session.authState == .signedIn(try makeIdentity(subjectA)))
        return SessionHarness(session: session, client: client, store: store)
    }

    @Test("a local-evidence session reads as not yet verified; a verified restoration does not")
    func localEvidenceIsObservable() async throws {
        let harness = try await restoreOffline(
            mirror: makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        )
        let offline = harness.session
        #expect(offline.isRestoredFromLocalEvidence)
        #expect(offline.restorationStatus == .idle)

        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens()),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let online = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: InMemoryTokenStore(), sessionClient: client
        ))
        await online.restoreSession()
        #expect(online.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(!online.isRestoredFromLocalEvidence)
    }

    @Test("while still offline, the first token acquisition tries to verify and never hands out an expired token")
    func offlineAcquisitionStaysHonest() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        let harness = try await restoreOffline(mirror: mirror)
        let session = harness.session
        let client = harness.client
        let store = harness.store

        do {
            _ = try await session.validToken()
            Issue.record("an expired mirror token must not be handed out")
        } catch let error as AppError {
            #expect(error.code == "offline", "got \(error.code)")
        }
        #expect(await client.refreshCallCount == 1)
        #expect(session.isRestoredFromLocalEvidence)
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(try store.load() == mirror)
    }

    @Test("an unexpired local-evidence token is still verified first, and served only when that cannot happen")
    func unexpiredLocalEvidenceTokenIsVerifiedFirst() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: 1_800, marker: "mirror")
        let harness = try await restoreOffline(mirror: mirror)
        let session = harness.session
        let client = harness.client

        #expect(try await session.validToken() == mirror.idToken)
        #expect(await client.refreshCallCount == 1, "a local-evidence session refreshes to verify first")
        #expect(session.isRestoredFromLocalEvidence)
    }

    @Test("the first successful refresh verifies the session and clears the fact")
    func firstSuccessfulRefreshClearsFact() async throws {
        let harness = try await restoreOffline(
            mirror: makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        )
        let session = harness.session
        let client = harness.client
        let store = harness.store
        let fresh = makeSessionTokens(marker: "online")
        await client.failRefreshes(with: nil)
        await client.setSession(.init(isSignedIn: true, tokens: fresh))

        #expect(try await session.validToken() == fresh.idToken)
        #expect(!session.isRestoredFromLocalEvidence)
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(try store.load() == fresh)
    }

    @Test("a genuine refresh failure once the network answers signs a local-evidence session out")
    func genuineFailureAfterReconnectSignsOut() async throws {
        let harness = try await restoreOffline(
            mirror: makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        )
        let session = harness.session
        let client = harness.client
        let store = harness.store
        await client.failRefreshes(with: amplifySessionExpiredError())

        await #expect(throws: (any Error).self) { _ = try await session.validToken() }

        #expect(session.authState == .signedOut)
        #expect(!session.isRestoredFromLocalEvidence)
        #expect(try store.load() == nil)
        #expect(await client.signOutCallCount == 1)
    }

    @Test("an authenticated success for the same account clears the fact; another account's does not")
    func authenticatedSuccessClearsFactForSameAccountOnly() async throws {
        let harness = try await restoreOffline(
            mirror: makeSessionTokens(subject: subjectA, expiresIn: 1_800, marker: "mirror")
        )
        let session = harness.session

        session.markReconnected(forAccountID: subjectB)
        #expect(session.isRestoredFromLocalEvidence, "a late success for another account changes nothing")

        session.markReconnected(forAccountID: subjectA)
        #expect(!session.isRestoredFromLocalEvidence)
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
    }

    @Test("an authenticated success for the same account also exits reconnecting")
    func authenticatedSuccessExitsReconnecting() async throws {
        let identity = try makeIdentity(subjectA)
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeSessionTokens()),
            refresher: StubTokenRefresher(),
            testIdentity: identity
        )
        await session.reportSessionError(.verifierUnavailable, forAccountID: subjectA)
        #expect(session.authState == .reconnecting)

        session.markReconnected(forAccountID: subjectB)
        #expect(session.authState == .reconnecting)

        session.markReconnected(forAccountID: subjectA)
        #expect(session.authState == .signedIn(identity))
    }
}
