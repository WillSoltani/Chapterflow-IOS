import Foundation
import Persistence
import Testing
@testable import AuthKit

@Suite("Sign-out truth")
@MainActor
struct SignOutTruthTests {
    @Test("sign-out serializes behind an in-flight provider sign-in")
    func signOutClearsLateProviderSignIn() async throws {
        let store = InMemoryTokenStore()
        let signedInSession = CognitoSessionSnapshot(
            isSignedIn: true,
            tokens: makeSessionTokens()
        )
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: false, tokens: nil),
            user: .init(userId: subjectA, username: "reader", email: nil),
            suspendSignIn: true,
            signInSession: signedInSession
        )
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        let signIn = Task { @MainActor in
            try await session.signIn(username: "reader@example.com", password: "password")
        }
        await client.waitForSignInCallCount(1)

        let signOut = Task { @MainActor in await session.signOut() }
        for _ in 0..<200 where session.authState != .unknown {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.authState == .unknown)
        #expect(await client.signOutCallCount == 0)

        await client.releaseSignIn(with: .success(.signedIn))

        await #expect(throws: CancellationError.self) { try await signIn.value }
        #expect(await signOut.value)
        await session.restoreSession()
        #expect(session.authState == .signedOut)
        #expect(session.currentIdentity == nil)
        #expect(try store.load() == nil)
    }

    @Test("failed Amplify local sign-out never publishes signed-out success")
    func failedLocalSignOutRestoresAuthoritativeState() async throws {
        let tokens = makeSessionTokens()
        let store = InMemoryTokenStore(tokens: tokens)
        let identity = try makeIdentity()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: tokens),
            user: .init(userId: subjectA, username: "reader", email: nil),
            signOutOutcome: .failedLocally
        )
        let session = SessionManager(
            authService: AuthService(
                config: makeAuthConfig(), tokenStore: store, sessionClient: client
            ),
            testIdentity: identity
        )

        #expect(await session.signOut() == false)
        #expect(session.authState == .signedIn(identity))
        #expect(session.currentIdentity == identity)
        #expect(try store.load() == tokens)
    }

    // Cancellation truth (deterministic, continuation-gated, no sleeps): a
    // sign-out that lands while account A's refresh is mid-flight must not leak
    // A's token into account B or the persisted mirror.
    @Test("sign-out mid-refresh cannot leak account A's token across accounts")
    func signOutMidRefreshCannotLeakAcrossAccounts() async throws {
        let store = InMemoryTokenStore() // empty → validToken must refresh
        let refresher = GatedTokenRefresher(
            tokens: makeSessionTokens(subject: subjectA, marker: "a")
        )
        let identityA = try makeIdentity(subjectA)
        let session = SessionManager(
            tokenStore: store,
            refresher: refresher,
            testIdentity: identityA
        )

        // Account A enters an in-flight refresh and is held at the gate.
        let aToken = Task { @MainActor in
            try await session.validToken(forAccountID: subjectA)
        }
        await refresher.waitUntilStarted()

        // Sign out A and sign in B while A's refresh is still gated.
        #expect(await session.signOut())
        let identityB = try makeIdentity(subjectB)
        let bTokens = makeSessionTokens(subject: subjectB, marker: "b")
        try session.establishSessionForTesting(identity: identityB, tokens: bTokens)

        // Only now release A's refresh; its result must reach neither A nor the store.
        await refresher.release()

        await #expect(throws: (any Error).self) { try await aToken.value }
        #expect(try store.load() == bTokens)
        #expect(session.currentIdentity == identityB)
        #expect(session.currentIdToken() == bTokens.idToken)
    }

    @Test("sign-out retains unsynced writes and surfaces a typed warning")
    func signOutSurfacesUnsyncedRetentionWarning() async throws {
        let store = InMemoryTokenStore(tokens: makeSessionTokens())
        let identity = try makeIdentity(subjectA)
        let session = SessionManager(
            tokenStore: store,
            refresher: StubTokenRefresher(),
            testIdentity: identity
        )
        // The composition layer injects a ModelContext-backed wiper; here we
        // stub it to confirm sign-out invokes it with the signed-out account
        // and surfaces its typed warning.
        session.unsyncedRetentionWiper = { accountID in
            UnsyncedRetentionWarning(accountID: accountID, retainedWriteCount: 3)
        }

        #expect(await session.signOut())
        #expect(
            session.lastUnsyncedRetentionWarning
                == UnsyncedRetentionWarning(accountID: subjectA, retainedWriteCount: 3)
        )
        #expect(try store.load() == nil)
    }

    @Test("sign-out without an injected wiper clears the mirror and warns nothing")
    func signOutWithoutWiperProducesNoWarning() async throws {
        let store = InMemoryTokenStore(tokens: makeSessionTokens())
        let session = SessionManager(
            tokenStore: store,
            refresher: StubTokenRefresher(),
            testIdentity: try makeIdentity(subjectA)
        )

        #expect(await session.signOut())
        #expect(session.lastUnsyncedRetentionWarning == nil)
        #expect(try store.load() == nil)
    }
}
