@preconcurrency import Amplify
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// EXPIRY (CL-091): an unrecoverable session end tells the reader so, once, on
/// Welcome, and nothing else ever claims to be an expiry.
@Suite("Session expiry notice")
@MainActor
struct SessionExpiryNoticeTests {
    private struct Harness {
        let client: ScriptedCognitoSessionClient
        let session: SessionManager
        let service: AuthService
        let store: any TokenStoring
        let notices: UserDefaultsAccountLifecycleNoticeStore
    }

    private func makeNotices() throws -> UserDefaultsAccountLifecycleNoticeStore {
        UserDefaultsAccountLifecycleNoticeStore(
            defaults: try #require(UserDefaults(suiteName: "test.authkit.expiry.\(UUID().uuidString)"))
        )
    }

    /// A signed-in session for subject A over a scripted client.
    private func signedInHarness(store tokenStore: (any TokenStoring)? = nil) throws -> Harness {
        let tokens = makeSessionTokens()
        let store = tokenStore ?? InMemoryTokenStore(tokens: tokens)
        let notices = try makeNotices()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: tokens),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let service = AuthService(
            config: makeAuthConfig(),
            tokenStore: store,
            sessionClient: client,
            sessionRecords: SessionEndRecords(notices: notices, mirrorDebt: NoopTokenMirrorDebtStore())
        )
        let session = SessionManager(authService: service, testIdentity: try makeIdentity())
        return Harness(client: client, session: session, service: service, store: store, notices: notices)
    }

    /// A cold launch: no identity yet, with the given mirror.
    private func coldHarness(mirror: StoredTokens?) throws -> Harness {
        let store = InMemoryTokenStore(tokens: mirror)
        let notices = try makeNotices()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens()),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let service = AuthService(
            config: makeAuthConfig(),
            tokenStore: store,
            sessionClient: client,
            sessionRecords: SessionEndRecords(notices: notices, mirrorDebt: NoopTokenMirrorDebtStore())
        )
        return Harness(
            client: client,
            session: SessionManager(authService: service),
            service: service,
            store: store,
            notices: notices
        )
    }

    private func makeModel(_ harness: Harness) -> AuthFlowModel {
        AuthFlowModel(
            authService: harness.service,
            sessionManager: harness.session,
            lifecycleNoticeStore: harness.notices,
            pendingVerificationStore: UserDefaultsPendingVerificationStore(
                defaults: UserDefaults(suiteName: "test.authkit.expiry.pending.\(UUID().uuidString)") ?? .standard
            )
        )
    }

    // MARK: Recorded

    @Test("an unrecoverable refresh records the notice, and Welcome shows it once")
    func unrecoverableRefreshRecordsNoticeOnce() async throws {
        let harness = try signedInHarness()
        await harness.client.failRefreshes(with: amplifySessionExpiredError())

        await #expect(throws: (any Error).self) { try await harness.session.refresh() }

        #expect(harness.session.authState == .signedOut)
        let first = makeModel(harness)
        #expect(first.lifecycleNotice == .sessionExpired)
        first.dismissLifecycleNotice()
        #expect(first.lifecycleNotice == nil)
        #expect(makeModel(harness).lifecycleNotice == nil, "the notice is shown once")
    }

    @Test("a revoked refresh token is the same expiry")
    func revokedRefreshTokenRecordsNotice() async throws {
        let harness = try signedInHarness()
        await harness.client.failRefreshes(with: AuthError.notAuthorized("revoked", "sign in", nil))

        await #expect(throws: (any Error).self) { try await harness.session.refresh() }

        #expect(harness.notices.takePending() == .sessionExpired)
    }

    @Test("a refreshed session for another subject ends the session and says so")
    func refreshedSubjectMismatchRecordsNotice() async throws {
        let harness = try signedInHarness()
        await harness.client.setSession(.init(isSignedIn: true, tokens: makeSessionTokens(subject: subjectB)))
        await harness.client.setUser(.init(userId: subjectB, username: "other", email: nil))

        await #expect(throws: (any Error).self) { try await harness.session.refresh() }

        #expect(harness.session.authState == .signedOut)
        #expect(harness.notices.takePending() == .sessionExpired)
    }

    @Test("a session with no provider client records the same expiry")
    func refresherSessionRecordsNotice() async throws {
        let notices = try makeNotices()
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeSessionTokens()),
            refresher: StubTokenRefresher(shouldFail: true),
            testIdentity: try makeIdentity()
        )
        session.sessionRecords = SessionEndRecords(notices: notices, mirrorDebt: NoopTokenMirrorDebtStore())

        await #expect(throws: (any Error).self) { try await session.refresh() }

        #expect(session.authState == .signedOut)
        #expect(notices.takePending() == .sessionExpired)
    }

    @Test("a cold launch that finds a prior session expired says so")
    func coldLaunchGenuineFailureWithMeasuredSessionRecordsNotice() async throws {
        let harness = try coldHarness(mirror: makeSessionTokens())
        await harness.client.failFetches(with: amplifySessionExpiredError())

        await harness.session.restoreSession()

        #expect(harness.session.authState == .signedOut)
        #expect(harness.notices.takePending() == .sessionExpired)
        #expect(try harness.store.load() == nil)
    }

    // MARK: Never recorded

    @Test("an explicit sign-out records nothing")
    func explicitSignOutRecordsNothing() async throws {
        let harness = try signedInHarness()

        #expect(await harness.session.signOut())

        #expect(harness.notices.takePending() == nil)
    }

    @Test("a transient refresh failure records nothing and keeps the session")
    func offlineRefreshRecordsNothing() async throws {
        let harness = try signedInHarness()
        await harness.client.failRefreshes(with: amplifyOfflineTokensError())

        await #expect(throws: (any Error).self) { try await harness.session.refresh() }

        #expect(harness.session.authState == .signedIn(try makeIdentity()))
        #expect(harness.notices.takePending() == nil)
    }

    @Test("a cold launch with no session records nothing")
    func coldLaunchWithNoSessionRecordsNothing() async throws {
        let harness = try coldHarness(mirror: nil)
        await harness.client.setSession(.init(isSignedIn: false, tokens: nil))

        await harness.session.restoreSession()

        #expect(harness.session.authState == .signedOut)
        #expect(harness.notices.takePending() == nil)
    }

    @Test("a stale mirror with no provider session is not an expiry")
    func coldLaunchSignedOutProviderRecordsNothing() async throws {
        let harness = try coldHarness(mirror: makeSessionTokens())
        await harness.client.setSession(.init(isSignedIn: false, tokens: nil))

        await harness.session.restoreSession()

        #expect(harness.notices.takePending() == nil)
    }

    @Test("a genuine failure with no measured session records nothing")
    func coldLaunchGenuineFailureWithEmptyMirrorRecordsNothing() async throws {
        let harness = try coldHarness(mirror: nil)
        await harness.client.failFetches(with: amplifySessionExpiredError())

        await harness.session.restoreSession()

        #expect(harness.session.authState == .signedOut)
        #expect(harness.notices.takePending() == nil)
    }

    @Test("a transient cold-launch failure records nothing")
    func coldLaunchTransientFailureRecordsNothing() async throws {
        let harness = try coldHarness(mirror: makeSessionTokens())
        await harness.client.failFetches(with: amplifyOfflineTokensError())

        await harness.session.restoreSession()

        #expect(harness.notices.takePending() == nil)
    }

    @Test("a Keychain failure ends the session without calling it an expiry")
    func mirrorSaveFailureRecordsNothing() async throws {
        let harness = try signedInHarness(store: SaveFailingTokenStore(tokens: makeSessionTokens()))

        await #expect(throws: (any Error).self) { try await harness.session.refresh() }

        #expect(harness.session.authState == .signedOut)
        #expect(harness.notices.takePending() == nil)
    }

    @Test("ending a deleted account's session records nothing of its own")
    func deletedAccountEndRecordsNothing() async throws {
        let harness = try signedInHarness()

        harness.session.endSessionForDeletedAccount()

        #expect(harness.notices.takePending() == nil)
    }

    /// Deletion and deactivation revoke the session, so a refresh can fail while
    /// their teardown runs. The notice that says what happened must survive it.
    @Test("an expiry during a deletion or deactivation never replaces its notice", arguments: [
        AccountLifecycleNotice.deleted, .deletedWithDataRemaining, .deactivated,
    ])
    func expiryNeverReplacesAPendingNotice(_ pending: AccountLifecycleNotice) async throws {
        let harness = try signedInHarness()
        harness.notices.record(pending)
        await harness.client.failRefreshes(with: amplifySessionExpiredError())

        await #expect(throws: (any Error).self) { try await harness.session.refresh() }

        #expect(harness.notices.takePending() == pending)
    }

    @Test("a deletion notice replaces a pending expiry")
    func deletionReplacesAPendingExpiry() throws {
        let notices = try makeNotices()
        notices.recordSessionExpiredUnlessPending()
        notices.record(.deleted)
        #expect(notices.takePending() == .deleted)
    }

    @Test("the notice claims nothing about unsynced work")
    func noticeClaimsNoUnsyncedWork() {
        let message = AccountLifecycleNotice.sessionExpired.message.lowercased()
        #expect(message.contains("expired"))
        #expect(message.contains("sign in again"))
        #expect(!message.contains("unsynced"))
        #expect(!message.contains("saved"))
    }
}

/// A token store whose `save` fails, as a full or unavailable Keychain would.
private final class SaveFailingTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: StoredTokens?

    init(tokens: StoredTokens?) {
        self.tokens = tokens
    }

    func save(_ tokens: StoredTokens) throws {
        throw PersistenceError.invalidTokenData
    }

    func load() throws -> StoredTokens? {
        lock.withLock { tokens }
    }

    func delete() throws {
        lock.withLock { tokens = nil }
    }
}
