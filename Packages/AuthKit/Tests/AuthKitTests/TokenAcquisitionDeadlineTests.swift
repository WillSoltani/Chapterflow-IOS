import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// DEADLINE (CR2-networking-auth-core-07), red-team F: the waiter deadline.
///
/// A token acquisition that needs a refresh used to wait on the shared refresh
/// flight with no bound, so one unanswered Cognito call stalled every API
/// request behind it. Invariant 7: each waiter gives up after
/// `SessionManager.tokenAcquisitionDeadline` (one constant, ≤ 15 s, below the
/// endpoint's 30 s overall deadline) with `AppError.offline` — or with the
/// mirror token when that has not actually expired (Invariant 5). The shared
/// flight is NOT cancelled for the other waiters (unlike `cancelRefreshWaiter`,
/// which cancels it when the last waiter leaves), and its late success still
/// saves the tokens exactly once.
@Suite("Token acquisition deadline")
@MainActor
struct TokenAcquisitionDeadlineTests {
    private func makeHeldRefresh(
        mirror: StoredTokens
    ) async throws -> SessionHarness<CountingTokenStore> {
        let store = CountingTokenStore(tokens: mirror)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: mirror),
            user: .init(userId: subjectA, username: "reader", email: nil),
            suspendRefresh: true
        )
        let session = SessionManager(
            authService: AuthService(config: makeAuthConfig(), tokenStore: store, sessionClient: client),
            testIdentity: try makeIdentity(subjectA)
        )
        let clock = ManualSessionClock()
        session.sessionClock = clock
        return SessionHarness(session: session, client: client, store: store, clock: clock)
    }

    @Test("the token-acquisition deadline is one constant of at most 15 s, below the 30 s endpoint deadline")
    func deadlineConstant() {
        #expect(SessionManager.tokenAcquisitionDeadline <= .seconds(15))
        #expect(SessionManager.tokenAcquisitionDeadline < .seconds(30))
        #expect(SessionManager.tokenAcquisitionDeadline > .zero)
    }

    @Test(
        "validToken with a suspended refresh throws .offline after the deadline; an earlier waiter is released the same way; the late success saves once",
        .timeLimit(.minutes(1))
    )
    func waitersTimeOutWithoutCancellingTheFlight() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -60, marker: "expired")
        let harness = try await makeHeldRefresh(mirror: mirror)
        let session = harness.session
        let client = harness.client
        let store = harness.store
        let clock = harness.clock

        let earlier = Task { try await session.validToken() }
        await client.waitForRefreshCallCount(1)
        await waitForRefreshWaiters(1, on: session)
        let later = Task { try await session.validToken() }
        await waitForRefreshWaiters(2, on: session)
        await clock.waitForSleepers(2)
        #expect(clock.requestedSleeps.allSatisfy { $0 == SessionManager.tokenAcquisitionDeadline })

        clock.advance(by: SessionManager.tokenAcquisitionDeadline)

        for waiter in [earlier, later] {
            switch await valueWithin(waiter, "a waiter released by the deadline") {
            case .success:
                Issue.record("an expired mirror token must not be handed out at the deadline")
            case .failure(let error):
                #expect((error as? AppError)?.code == "offline", "got \(error)")
            }
        }
        #expect(await client.refreshCallCount == 1, "the deadline must not start a second refresh")
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(store.saveCount == 0)

        let refreshed = makeSessionTokens(marker: "late")
        await client.releaseRefresh(with: .success(.init(isSignedIn: true, tokens: refreshed)))
        await waitUntil("the late refresh lands") { store.saveCount > 0 }
        #expect(try store.load() == refreshed)
        #expect(store.saveCount == 1, "the late success saves the tokens exactly once")
        #expect(try await session.validToken() == refreshed.idToken)
        #expect(await client.refreshCallCount == 1)
    }

    @Test("at the deadline an unexpired mirror token is returned instead of .offline")
    func unexpiredMirrorTokenAtDeadline() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: 120, marker: "near-expiry")
        let harness = try await makeHeldRefresh(mirror: mirror)
        let session = harness.session
        let client = harness.client
        let clock = harness.clock

        let waiter = Task { try await session.validToken() }
        await client.waitForRefreshCallCount(1)
        await clock.waitForSleepers(1)
        clock.advance(by: SessionManager.tokenAcquisitionDeadline)

        let result = await valueWithin(waiter, "a waiter released by the deadline")
        #expect((try? result.get()) == mirror.idToken)
        await client.releaseRefresh(with: .failure(amplifyOfflineTokensError()))
    }

    @Test("a waiter answered before the deadline disarms its timer")
    func answeredWaiterDisarmsTimer() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -60, marker: "expired")
        let harness = try await makeHeldRefresh(mirror: mirror)
        let session = harness.session
        let client = harness.client
        let clock = harness.clock

        let waiter = Task { try await session.validToken() }
        await client.waitForRefreshCallCount(1)
        await clock.waitForSleepers(1)
        let refreshed = makeSessionTokens(marker: "prompt")
        await client.releaseRefresh(with: .success(.init(isSignedIn: true, tokens: refreshed)))

        #expect(try await waiter.value == refreshed.idToken)
        await waitUntil("the waiter's deadline timer is cancelled") { clock.pendingSleeperCount == 0 }
    }
}
