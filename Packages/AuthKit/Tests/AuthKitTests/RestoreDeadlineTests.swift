import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// DEADLINE (CR2-networking-auth-core-07), red-team E: the restore race.
///
/// Restoration used to have no app-owned deadline, so a `fetchAuthSession`
/// that never answered kept launch on `.unknown`'s bare "Loading" spinner
/// forever. Invariant 6: within `SessionManager.restoreDeadline` (one
/// constant, ≤ 10 s, on the injected clock) launch resolves to signed in from
/// local evidence, signed out (genuine), or the retry state, whose
/// `retryRestoration()` re-runs restoration exactly once per call. The
/// deadline neither cancels the in-flight restoration nor takes a new
/// generation, so a late result still lands: a late verified session upgrades
/// local evidence, a late genuine failure signs out, a late transient result
/// changes nothing.
///
/// The retry state is `restorationStatus == .retryAvailable` while `authState`
/// stays `.unknown` (the shell renders it in place of the spinner, AppRootView's
/// `.unknown` branch); `AuthState` gains no case.
@Suite("Restore deadline")
@MainActor
struct RestoreDeadlineTests {
    private func makeHeldRestoration(
        mirror: StoredTokens?
    ) async -> SessionHarness<InMemoryTokenStore> {
        let store = InMemoryTokenStore(tokens: mirror)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens(marker: "verified")),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.suspendFetches()
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))
        let clock = ManualSessionClock()
        session.sessionClock = clock
        return SessionHarness(session: session, client: client, store: store, clock: clock)
    }

    @Test("the restore deadline is one constant of at most 10 s, slept on the injected clock")
    func deadlineConstant() async throws {
        #expect(SessionManager.restoreDeadline <= .seconds(10))
        #expect(SessionManager.restoreDeadline > .zero)
        let harness = await makeHeldRestoration(mirror: nil)
        let session = harness.session
        let client = harness.client
        let clock = harness.clock

        let restore = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(1)
        await clock.waitForSleepers(1)

        #expect(clock.requestedSleeps.first == SessionManager.restoreDeadline)
        #expect(session.restorationStatus == .restoring)
        await client.releaseFetch(at: 0, with: .success(.init(isSignedIn: false, tokens: nil)))
        await restore.value
    }

    @Test(
        "a suspended restoration reaches the retry state at the deadline; a late transient result changes nothing; Try again re-runs it exactly once",
        .timeLimit(.minutes(1))
    )
    func suspendedRestorationReachesRetryState() async throws {
        let harness = await makeHeldRestoration(mirror: nil)
        let session = harness.session
        let client = harness.client
        let store = harness.store
        let clock = harness.clock

        let first = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(1)
        await clock.waitForSleepers(1)
        #expect(session.authState == .unknown)
        #expect(session.restorationStatus == .restoring)

        clock.advance(by: SessionManager.restoreDeadline)
        await waitUntil("the deadline resolves restoration") { session.restorationStatus != .restoring }

        #expect(session.restorationStatus == .retryAvailable)
        #expect(session.currentIdentity == nil)
        #expect(session.authState != .signedOut, "an unreachable sign-in service is not a sign-out")
        #expect(await client.signOutCallCount == 0)

        // The original restoration finally fails on the network: nothing moves.
        await client.releaseFetch(at: 0, with: .failure(amplifyOfflineTokensError()))
        await first.value
        #expect(session.restorationStatus == .retryAvailable)
        #expect(await client.signOutCallCount == 0)
        #expect(try store.load() == nil)

        // Try again: exactly one new restoration per call from the retry state.
        #expect(session.retryRestoration())
        await client.waitForFetchCallCount(2)
        #expect(session.restorationStatus == .restoring)
        #expect(!session.retryRestoration(), "a second tap while restoring starts nothing")
        #expect(await client.fetchCallCount == 2)

        let verified = makeSessionTokens(marker: "retried")
        await client.releaseFetch(at: 0, with: .success(.init(isSignedIn: true, tokens: verified)))
        await waitUntil("the retried restoration commits") { session.currentIdentity != nil }
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(session.restorationStatus == .idle)
        #expect(!session.isRestoredFromLocalEvidence)
        #expect(try store.load() == verified)
    }

    @Test(
        "a late transient result after the deadline changes nothing, even when local evidence has become usable since",
        .timeLimit(.minutes(1))
    )
    func lateTransientResultIgnoresEvidenceThatAppearedAfterTheDeadline() async throws {
        // At the deadline Amplify's local store cannot answer, so restoration
        // settles in the retry state. Before the original fetch finally fails on
        // the network, the local store answers again for the mirror's subject.
        // The late transient result must not re-resolve the settled restoration
        // (it would sign in from local evidence here): only Try again re-runs it.
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        let harness = await makeHeldRestoration(mirror: mirror)
        let session = harness.session
        let client = harness.client
        let store = harness.store
        let clock = harness.clock
        await client.failCurrentUser(with: amplifyOfflineTokensError())

        let restore = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(1)
        await clock.waitForSleepers(1)
        clock.advance(by: SessionManager.restoreDeadline)
        await waitUntil("the deadline resolves restoration") { session.restorationStatus != .restoring }
        #expect(session.restorationStatus == .retryAvailable)
        let lookupsAtDeadline = await client.currentUserCallCount
        #expect(lookupsAtDeadline == 1, "the deadline consulted local evidence once")

        await client.failCurrentUser(with: nil)
        await client.releaseFetch(at: 0, with: .failure(amplifyOfflineTokensError()))
        await restore.value

        #expect(session.restorationStatus == .retryAvailable, "only Try again re-runs a settled restoration")
        #expect(session.currentIdentity == nil)
        #expect(session.authState == .unknown)
        #expect(!session.isRestoredFromLocalEvidence)
        #expect(await client.currentUserCallCount == lookupsAtDeadline, "the late result consulted no evidence")
        #expect(await client.signOutCallCount == 0)
        #expect(try store.load() == mirror)
    }

    @Test(
        "with a same-subject mirror the deadline restores from local evidence, and a late verified session upgrades it",
        .timeLimit(.minutes(1))
    )
    func deadlineRestoresLocalEvidenceThenUpgrades() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        let harness = await makeHeldRestoration(mirror: mirror)
        let session = harness.session
        let client = harness.client
        let store = harness.store
        let clock = harness.clock

        let restore = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(1)
        await clock.waitForSleepers(1)
        clock.advance(by: SessionManager.restoreDeadline)
        await waitUntil("the deadline restores from local evidence") { session.currentIdentity != nil }

        let identity = try makeIdentity(subjectA)
        #expect(session.authState == .signedIn(identity))
        #expect(session.isRestoredFromLocalEvidence)
        #expect(session.restorationStatus == .idle)
        #expect(try store.load() == mirror)
        #expect(await client.signOutCallCount == 0)

        let verified = makeSessionTokens(marker: "late-verified")
        await client.releaseFetch(at: 0, with: .success(.init(isSignedIn: true, tokens: verified)))
        await restore.value
        #expect(session.authState == .signedIn(identity))
        #expect(!session.isRestoredFromLocalEvidence, "a verified session is no longer local evidence")
        #expect(try store.load() == verified)
    }

    @Test("a late genuine failure after the deadline signs out", .timeLimit(.minutes(1)))
    func lateGenuineFailureSignsOut() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        let harness = await makeHeldRestoration(mirror: mirror)
        let session = harness.session
        let client = harness.client
        let store = harness.store
        let clock = harness.clock

        let restore = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(1)
        await clock.waitForSleepers(1)
        clock.advance(by: SessionManager.restoreDeadline)
        await waitUntil("the deadline restores from local evidence") { session.currentIdentity != nil }

        await client.releaseFetch(at: 0, with: .failure(amplifySessionExpiredError()))
        await restore.value

        #expect(session.authState == .signedOut)
        #expect(session.currentIdentity == nil)
        #expect(try store.load() == nil)
        #expect(await client.signOutCallCount == 1)
    }

    @Test(
        "a late verified session for a different subject than the local evidence fails closed",
        .timeLimit(.minutes(1))
    )
    func lateVerifiedSessionForAnotherSubjectFailsClosed() async throws {
        let mirror = makeSessionTokens(subject: subjectA, expiresIn: -600, marker: "mirror")
        let harness = await makeHeldRestoration(mirror: mirror)
        let session = harness.session
        let client = harness.client
        let store = harness.store
        let clock = harness.clock

        let restore = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(1)
        await clock.waitForSleepers(1)
        clock.advance(by: SessionManager.restoreDeadline)
        await waitUntil("the deadline restores from local evidence") { session.currentIdentity != nil }
        #expect(session.currentIdentity?.subject == subjectA)

        await client.setUser(.init(userId: subjectB, username: "reader-b", email: nil))
        await client.releaseFetch(at: 0, with: .success(.init(
            isSignedIn: true, tokens: makeSessionTokens(subject: subjectB, marker: "b")
        )))
        await restore.value

        #expect(session.authState == .signedOut, "an account switch is never silent")
        #expect(session.currentIdentity == nil)
        #expect(try store.load() == nil)
    }

    @Test("a restoration that answers before the deadline disarms it")
    func answeredRestorationDisarmsDeadline() async throws {
        let harness = await makeHeldRestoration(mirror: nil)
        let session = harness.session
        let client = harness.client
        let clock = harness.clock

        let restore = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(1)
        await clock.waitForSleepers(1)
        await client.releaseFetch(at: 0, with: .success(.init(
            isSignedIn: true, tokens: makeSessionTokens(marker: "prompt")
        )))
        await restore.value
        await waitUntil("the deadline timer is cancelled") { clock.pendingSleeperCount == 0 }

        clock.advance(by: SessionManager.restoreDeadline)
        #expect(session.authState == .signedIn(try makeIdentity(subjectA)))
        #expect(session.restorationStatus == .idle)
    }
}
