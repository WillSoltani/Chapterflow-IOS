import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

// D2-CORRUPTION-POLICY = READ_ONLY_DEGRADE_CONSENTED_RESET, verified through the
// live SessionManager token-access path (not just the Persistence primitives):
// a corrupt/unreadable mirror degrades read-only with a typed reason, never a
// silent refresh, and only an explicit consent call performs the destructive
// reset.
@Suite("Local auth corruption policy")
@MainActor
struct LocalAuthCorruptionTests {
    @Test("corrupt token mirror degrades read-only with a typed reason, never a silent refresh")
    func corruptMirrorDegradesReadOnly() async throws {
        let original = makeSessionTokens()
        // Persistently undecodable bytes: every load throws invalidTokenData.
        let store = ThrowingLoadTokenStore(tokens: original, loadFailures: .max)
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens(marker: "repaired")),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(
            authService: AuthService(
                config: makeAuthConfig(), tokenStore: store, sessionClient: client
            ),
            testIdentity: try makeIdentity()
        )

        // The async accessor is off the render path, so it records the typed
        // degrade transition on a corrupt mirror.
        await #expect(throws: LocalAuthDegraded(reason: .corruptTokenData)) {
            try await session.validToken()
        }
        // No network refresh masked the corruption, and the bytes were retained.
        #expect(await client.refreshCallCount == 0)
        #expect(store.snapshot == original)
        #expect(session.localAuthDegrade == .corruptTokenData)
        #expect(session.currentIdToken() == nil)

        // The synchronous getter runs during SwiftUI body evaluation, so it MUST
        // be side-effect-free: on a corrupt mirror it returns nil and never
        // mutates the @Observable degrade state (both when already clear and when
        // already degraded).
        let sync = SessionManager(
            authService: AuthService(
                config: makeAuthConfig(),
                tokenStore: ThrowingLoadTokenStore(tokens: makeSessionTokens(), loadFailures: .max),
                sessionClient: ScriptedCognitoSessionClient(
                    session: .init(isSignedIn: true, tokens: makeSessionTokens(marker: "repaired")),
                    user: .init(userId: subjectA, username: "reader", email: nil)
                )
            ),
            testIdentity: try makeIdentity()
        )
        #expect(sync.localAuthDegrade == nil)
        #expect(sync.currentIdToken() == nil)
        #expect(sync.localAuthDegrade == nil)
    }

    @Test("consent-gated reset is the only path that clears a corrupt mirror")
    func consentGatedResetClearsCorruptMirror() async throws {
        let store = ThrowingLoadTokenStore(tokens: makeSessionTokens(), loadFailures: .max)
        let session = SessionManager(
            tokenStore: store,
            refresher: StubTokenRefresher(),
            testIdentity: try makeIdentity()
        )
        // Enter the degraded state via the async accessor — the synchronous
        // getter is now side-effect-free and never records the degrade.
        await #expect(throws: LocalAuthDegraded(reason: .corruptTokenData)) {
            try await session.validToken()
        }
        #expect(session.localAuthDegrade == .corruptTokenData)

        // Withheld consent is a no-op: the corrupt bytes are retained.
        #expect(try session.resetLocalAuthState(consent: LocalResetConsent(granted: false)) == false)
        #expect(store.snapshot != nil)
        #expect(session.localAuthDegrade == .corruptTokenData)

        // Granted consent is the only destructive clear.
        #expect(try session.resetLocalAuthState(consent: LocalResetConsent(granted: true)) == true)
        #expect(store.snapshot == nil)
        #expect(session.localAuthDegrade == nil)
        #expect(session.authState == .signedOut)
    }
}
