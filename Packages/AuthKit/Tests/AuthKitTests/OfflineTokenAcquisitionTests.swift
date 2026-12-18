@preconcurrency import Amplify
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// NETMAP (CR2-networking-auth-core-03), red-team C: token acquisition whose
/// refresh fails on the network.
///
/// `validToken()` proactively refreshes a token inside its 5-minute window.
/// Offline, Amplify's forced `fetchAuthSession` fails with
/// `AuthError.service(…, AWSCognitoAuthError.network)`, which used to map to
/// `.server(code: "auth_service")` and so bypassed every screen's `.offline`
/// cache/queue fallback. Invariant 5: a transient refresh failure returns the
/// mirror token when it has not actually expired, otherwise throws
/// `AppError.offline`; the session stays signed in; cancellation stays
/// `CancellationError`.
@Suite("Offline token acquisition")
@MainActor
struct OfflineTokenAcquisitionTests {
    private func makeSignedInSession(
        mirror: StoredTokens,
        refreshFailure: Error?,
        suspendRefresh: Bool = false
    ) async throws -> SessionHarness<InMemoryTokenStore> {
        let store = InMemoryTokenStore(tokens: mirror)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: mirror),
            user: .init(userId: subjectA, username: "reader", email: nil),
            suspendRefresh: suspendRefresh
        )
        await client.failRefreshes(with: refreshFailure)
        let session = SessionManager(
            authService: AuthService(config: makeAuthConfig(), tokenStore: store, sessionClient: client),
            testIdentity: try makeIdentity(subjectA)
        )
        return SessionHarness(session: session, client: client, store: store)
    }

    @Test("a token valid for 120 s whose refresh fails offline returns that token")
    func unexpiredMirrorTokenSurvivesOfflineRefresh() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: 120, marker: "mirror")
        let harness = try await makeSignedInSession(
            mirror: mirror,
            refreshFailure: amplifyOfflineTokensError()
        )
        let session = harness.session
        let client = harness.client
        let store = harness.store

        let token = try await session.validToken()

        #expect(token == mirror.idToken)
        #expect(await client.refreshCallCount == 1, "the proactive refresh was attempted")
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(try store.load() == mirror)
    }

    @Test("an expired token whose refresh fails offline throws .offline")
    func expiredMirrorTokenThrowsOffline() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -60, marker: "mirror")
        let harness = try await makeSignedInSession(
            mirror: mirror,
            refreshFailure: amplifyOfflineTokensError()
        )
        let session = harness.session
        let client = harness.client
        let store = harness.store

        do {
            _ = try await session.validToken()
            Issue.record("an expired token must not be handed out")
        } catch let error as AppError {
            #expect(error.code == "offline", "got \(error.code)")
        }
        #expect(await client.refreshCallCount == 1)
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(try store.load() == mirror)
        #expect(await client.signOutCallCount == 0)
    }

    @Test("a URLError transport refresh failure reads as offline, never auth_service")
    func transportRefreshFailureReadsOffline() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -60, marker: "mirror")
        let harness = try await makeSignedInSession(
            mirror: mirror,
            refreshFailure: URLError(.timedOut)
        )
        let session = harness.session
        let store = harness.store

        do {
            _ = try await session.validToken()
            Issue.record("an expired token must not be handed out")
        } catch let error as AppError {
            #expect(error.code == "offline", "got \(error.code)")
        }
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(try store.load() == mirror)
    }

    @Test("a revoked refresh (notAuthorized on refresh) is a genuine failure that signs out")
    func notAuthorizedOnRefreshSignsOut() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -60, marker: "mirror")
        let harness = try await makeSignedInSession(
            mirror: mirror,
            refreshFailure: AuthError.notAuthorized("Refresh Token has been revoked", "Sign in", nil)
        )
        let session = harness.session
        let client = harness.client
        let store = harness.store

        await #expect(throws: (any Error).self) { _ = try await session.validToken() }

        #expect(session.authState == .signedOut)
        #expect(session.currentIdentity == nil)
        #expect(try store.load() == nil)
        #expect(await client.signOutCallCount == 1)
    }

    @Test("cancelling a token acquisition stays CancellationError")
    func cancellationStaysCancellation() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: 60, marker: "mirror")
        let harness = try await makeSignedInSession(
            mirror: mirror,
            refreshFailure: nil,
            suspendRefresh: true
        )
        let session = harness.session
        let client = harness.client

        let acquisition = Task { try await session.validToken() }
        await client.waitForRefreshCallCount(1)
        await waitForRefreshWaiters(1, on: session)
        acquisition.cancel()

        await #expect(throws: CancellationError.self) { _ = try await acquisition.value }
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        await client.releaseRefresh(with: .failure(CancellationError()))
    }
}
