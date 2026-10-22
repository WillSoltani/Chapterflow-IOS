import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// STAGGER (CR2-networking-auth-core-10), red-team K, the AuthKit half.
///
/// The refresh single-flight coalesced only OVERLAPPING callers, so requests
/// that all sent token T but whose 401s arrived one after another each forced
/// a fresh Cognito refresh. Invariant 13: a refresh names the token the failing
/// request sent; when the mirror already holds a newer token for the same
/// account, that token is the answer and no Cognito refresh runs. A request
/// that sent the newer token T′ and still gets 401 does refresh. Single-flight,
/// generation guards and the account check are preserved. (`APIClient` and
/// `AccountBoundSessionTokenProvider` adopt this in later stages.)
@Suite("Staggered refresh")
@MainActor
struct StaggeredRefreshTests {
    private func makeSignedInSession(
        mirror: StoredTokens
    ) async throws -> SessionHarness<InMemoryTokenStore> {
        let store = InMemoryTokenStore(tokens: mirror)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: mirror),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(
            authService: AuthService(config: makeAuthConfig(), tokenStore: store, sessionClient: client),
            testIdentity: try makeIdentity(subjectA)
        )
        return SessionHarness(session: session, client: client, store: store)
    }

    @Test("three requests that sent T and are rejected one after another cause one Cognito refresh; a 401 for T′ refreshes again")
    func staggeredRejectionsShareOneRefresh() async throws {
        let tokenT = makeSessionTokens(subject: subjectA, expiresIn: 3_000, marker: "t")
        let tokenTPrime = makeSessionTokens(subject: subjectA, expiresIn: 3_600, marker: "t-prime")
        let tokenTDoublePrime = makeSessionTokens(subject: subjectA, expiresIn: 3_500, marker: "t-double-prime")
        #expect(Set([tokenT.idToken, tokenTPrime.idToken, tokenTDoublePrime.idToken]).count == 3)
        let harness = try await makeSignedInSession(mirror: tokenT)
        let session = harness.session
        let client = harness.client
        let store = harness.store
        await client.setSession(.init(isSignedIn: true, tokens: tokenTPrime))

        var replays: [String] = []
        for _ in 0..<3 {
            replays.append(try await session.refresh(forAccountID: subjectA, replacing: tokenT.idToken))
        }

        #expect(replays == Array(repeating: tokenTPrime.idToken, count: 3))
        #expect(await client.refreshCallCount == 1)
        #expect(try store.load() == tokenTPrime)

        await client.setSession(.init(isSignedIn: true, tokens: tokenTDoublePrime))
        let afterTPrime = try await session.refresh(forAccountID: subjectA, replacing: tokenTPrime.idToken)

        #expect(afterTPrime == tokenTDoublePrime.idToken)
        #expect(await client.refreshCallCount == 2)
    }

    @Test("a stale-token refresh joins a flight that is already running")
    func staleTokenRefreshJoinsRunningFlight() async throws {
        let tokenT = makeSessionTokens(subject: subjectA, expiresIn: 3_000, marker: "t")
        let tokenTPrime = makeSessionTokens(subject: subjectA, expiresIn: 3_600, marker: "t-prime")
        let harness = try await makeSignedInSession(mirror: tokenT)
        let session = harness.session
        let client = harness.client
        await client.suspendRefreshes()

        let first = Task { try await session.refresh(replacing: tokenT.idToken) }
        await client.waitForRefreshCallCount(1)
        await waitForRefreshWaiters(1, on: session)
        let second = Task { try await session.refresh(replacing: tokenT.idToken) }
        await waitForRefreshWaiters(2, on: session)

        await client.releaseRefresh(with: .success(.init(isSignedIn: true, tokens: tokenTPrime)))
        #expect(try await first.value == tokenTPrime.idToken)
        #expect(try await second.value == tokenTPrime.idToken)
        #expect(await client.refreshCallCount == 1)
    }

    @Test("another account's stale-token refresh is refused without a Cognito call")
    func otherAccountIsRefused() async throws {
        let tokenT = makeSessionTokens(subject: subjectA, expiresIn: 3_000, marker: "t")
        let harness = try await makeSignedInSession(mirror: tokenT)
        let session = harness.session
        let client = harness.client
        let store = harness.store

        await #expect(throws: AppError.self) {
            _ = try await session.refresh(forAccountID: subjectB, replacing: tokenT.idToken)
        }
        #expect(await client.refreshCallCount == 0)
        #expect(try store.load() == tokenT)
    }

    @Test("a mirror token issued BEFORE the rejected one is never preferred over a refresh")
    func olderMirrorTokenIsNotPreferred() async throws {
        let older = StoredTokens(
            idToken: makeIDToken(subject: subjectA, expiresIn: 3_600, clockOffset: -600),
            accessToken: "access-older",
            refreshToken: "refresh-older",
            expiresAt: Date().addingTimeInterval(3_000)
        )
        let rejected = makeIDToken(subject: subjectA, expiresIn: 3_600)
        let refreshed = makeSessionTokens(subject: subjectA, expiresIn: 3_500, marker: "refreshed")
        let harness = try await makeSignedInSession(mirror: older)
        let session = harness.session
        let client = harness.client
        await client.setSession(.init(isSignedIn: true, tokens: refreshed))

        let replay = try await session.refresh(replacing: rejected)

        #expect(replay == refreshed.idToken)
        #expect(await client.refreshCallCount == 1)
    }
}
