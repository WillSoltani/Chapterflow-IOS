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
        // Bounded waits: a regression that answers without a refresh must fail
        // here, never park the lane (a qualification lane must be unable to hang).
        await client.waitForRefreshCallCount(1, within: .seconds(10))
        await waitForRefreshWaiters(1, on: session)
        let second = Task { try await session.refresh(replacing: tokenT.idToken) }
        await waitForRefreshWaiters(2, on: session)

        await client.releaseRefresh(with: .success(.init(isSignedIn: true, tokens: tokenTPrime)))
        #expect(try await valueWithin(first, "the first stale-token refresh").get() == tokenTPrime.idToken)
        #expect(try await valueWithin(second, "the joining stale-token refresh").get() == tokenTPrime.idToken)
        #expect(await client.refreshCallCount == 1)
    }

    @Test("a stale-token refresh joins a running flight even when the mirror already holds a newer token")
    func staleTokenRefreshJoinsRunningFlightOverNewerMirror() async throws {
        // The mirror holds T′, issued after T. A request that sent T′ was
        // rejected, so a flight is replacing T′. A request that sent T arrives
        // during that flight: T′ is the token the server just refused, so the
        // waiter must join the flight and replay with its answer T″, never
        // take T′ from the mirror ahead of the flight.
        let tokenT = makeIDToken(subject: subjectA, expiresIn: 3_600, clockOffset: -600)
        let tokenTPrime = makeSessionTokens(subject: subjectA, expiresIn: 3_600, marker: "t-prime")
        let tokenTDoublePrime = makeSessionTokens(subject: subjectA, expiresIn: 3_500, marker: "t-double-prime")
        #expect(Set([tokenT, tokenTPrime.idToken, tokenTDoublePrime.idToken]).count == 3)
        let harness = try await makeSignedInSession(mirror: tokenTPrime)
        let session = harness.session
        let client = harness.client
        let store = harness.store
        await client.suspendRefreshes()

        let rejectedNewest = Task { try await session.refresh(replacing: tokenTPrime.idToken) }
        await client.waitForRefreshCallCount(1, within: .seconds(10))
        await waitForRefreshWaiters(1, on: session)
        let rejectedOlder = Task { try await session.refresh(replacing: tokenT) }
        await waitForRefreshWaiters(2, on: session)
        #expect(session.refreshWaiterCount == 2, "the older-token waiter joined the running flight")

        await client.releaseRefresh(with: .success(.init(isSignedIn: true, tokens: tokenTDoublePrime)))
        #expect(try await valueWithin(rejectedNewest, "the newest-token refresh").get() == tokenTDoublePrime.idToken)
        #expect(
            try await valueWithin(rejectedOlder, "the older-token refresh").get() == tokenTDoublePrime.idToken,
            "the joining waiter replays with the flight's answer, not the rejected mirror token"
        )
        #expect(await client.refreshCallCount == 1)
        #expect(try store.load() == tokenTDoublePrime)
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

    @Test("account B is never handed account A's newer mirror token, and Cognito is not called")
    func otherAccountNeverReceivesANewerMirrorToken() async throws {
        // The mirror holds a NEWER token for A than the one the request sent, so
        // only the account check stands between B's request and A's token.
        let newerA = makeSessionTokens(subject: subjectA, expiresIn: 3_600, marker: "newer-a")
        let staleA = makeIDToken(subject: subjectA, expiresIn: 3_600, clockOffset: -600)
        let harness = try await makeSignedInSession(mirror: newerA)

        await #expect(throws: AppError.self) {
            _ = try await harness.session.refresh(forAccountID: subjectB, replacing: staleA)
        }
        #expect(await harness.client.refreshCallCount == 0)
        #expect(try harness.store.load() == newerA)
        // The same request for A is answered from the mirror, so the account check
        // (not an empty mirror) is what refused B.
        #expect(try await harness.session.refresh(forAccountID: subjectA, replacing: staleA) == newerA.idToken)
        #expect(await harness.client.refreshCallCount == 0)
    }

    @Test("an expired mirror token is never the replay token, however much newer it is")
    func expiredMirrorTokenIsNotTheReplayToken() async throws {
        // Issued after the rejected token (so it is newer) but already expired.
        let expiredMirror = StoredTokens(
            idToken: makeIDToken(subject: subjectA, expiresIn: 600, clockOffset: -3_600),
            accessToken: "access-expired",
            refreshToken: "refresh-expired",
            expiresAt: Date().addingTimeInterval(-3_000)
        )
        let rejected = makeIDToken(subject: subjectA, expiresIn: 3_600, clockOffset: -7_200)
        let refreshed = makeSessionTokens(subject: subjectA, expiresIn: 3_600, marker: "refreshed")
        let harness = try await makeSignedInSession(mirror: expiredMirror)
        await harness.client.setSession(.init(isSignedIn: true, tokens: refreshed))

        let replay = try await harness.session.refresh(replacing: rejected)

        #expect(replay == refreshed.idToken, "an expired token would fail the replay a second time")
        #expect(await harness.client.refreshCallCount == 1)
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
