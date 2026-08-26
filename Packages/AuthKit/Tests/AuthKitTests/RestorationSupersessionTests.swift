import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// The auth-stream half of WP-CONC-AUDIT-01 acceptance 3.
///
/// `SessionManager.restoreSession()` is re-triggered by configuration and by
/// app foregrounding, so two restorations can be in flight at once. The manager
/// holds only ONE (`restorationTask`) and bumps `sessionGeneration` when a new
/// one starts, which is what makes the older one's answer inadmissible.
///
/// AuthKit already pins that rule for the REFRESH flight ("generation A refresh
/// cannot mutate generation B", "refresh completion after sign-out is
/// discarded"). Restoration reaches the same session state by a separate code
/// path — `startRestoration` → `finishRestoration` → `commit` — and nothing
/// exercised its supersession. This does.
@Suite("Restoration supersession")
@MainActor
struct RestorationSupersessionTests {

    @Test("a superseded restoration cannot commit its tokens, even arriving last", .timeLimit(.minutes(1)))
    func supersededRestorationCannotCommit() async throws {
        let store = InMemoryTokenStore()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens(marker: "first")),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        await client.suspendFetches()
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(), tokenStore: store, sessionClient: client
        ))

        // Restoration one, held at the provider.
        let first = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(1)

        // Restoration two, started while one is still in flight. This is the
        // re-trigger: it takes a new generation and cancels the held task.
        let second = Task { await session.restoreSession() }
        await client.waitForFetchCallCount(2)
        #expect(await client.heldFetchCount == 2, "both restorations should be in flight")

        // Acceptance 3 asks for CANCELLATION, not merely for the older answer to
        // lose. Those are different claims here, and the outcome assertions
        // below cannot tell them apart: supersession is defended three deep —
        // `beginNewGeneration()` cancels, `finishRestoration` re-checks the
        // generation, and `commit` re-checks it twice more — so deleting
        // `restorationTask?.cancel()` leaves every other assertion in this test
        // green. Measured: all three layers must be stripped before the token
        // assertion goes red. This line is the one that fails on the first.
        await client.waitForFetchCancellationCount(1)
        #expect(
            await client.observedFetchCancellations == 1,
            "re-triggering restoration did not cancel the prior in-flight task"
        )

        // The SECOND answer lands first and is the one the session may keep.
        await client.releaseFetch(at: 1, with: .success(
            .init(isSignedIn: true, tokens: makeSessionTokens(marker: "second"))
        ))
        await second.value

        #expect(session.currentIdentity == (try makeIdentity()))
        #expect(try store.load()?.accessToken == "access-second")

        // Now the superseded restoration returns — successfully, and last. If it
        // were still admissible it would overwrite the live session's tokens
        // with the older ones it happened to be holding.
        await client.releaseFetch(at: 0, with: .success(
            .init(isSignedIn: true, tokens: makeSessionTokens(marker: "first"))
        ))
        await first.value

        #expect(try store.load()?.accessToken == "access-second")
        #expect(session.currentIdentity == (try makeIdentity()))
        #expect(session.authState == .signedIn(try makeIdentity()))
    }
}
