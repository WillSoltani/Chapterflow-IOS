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

    // MARK: - Token mirror deletion is confirmed by re-read (MIRROR, CL-062)

    @Test("a surviving Keychain item is never reported as signed out", arguments: MirrorDeleteFailure.allCases)
    func survivingKeychainItemIsNeverReportedSignedOut(_ failure: MirrorDeleteFailure) async throws {
        let tokens = makeSessionTokens()
        let store = StubbornTokenStore(tokens: tokens, failure: failure)
        let identity = try makeIdentity()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: tokens),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(
            authService: AuthService(config: makeAuthConfig(), tokenStore: store, sessionClient: client),
            testIdentity: identity
        )

        #expect(await session.signOut() == false)
        #expect(session.authState == .signedIn(identity))
        #expect(session.currentIdentity == identity)
        #expect(try store.load() == tokens)
        // The surviving item is the sign-out's failure, so a retry can finish it.
        store.failure = nil
        #expect(await session.signOut())
        #expect(session.authState == .signedOut)
        #expect(try store.load() == nil)
    }

    @Test("a surviving item with no session to hand back still fails, and is owed")
    func survivingItemWithoutAnIdentityIsOwed() async throws {
        let store = StubbornTokenStore(tokens: makeSessionTokens(), failure: .deleteThrows)
        let debt = InMemoryTokenMirrorDebtStore()
        let session = SessionManager(tokenStore: store)
        session.sessionRecords = SessionEndRecords(notices: NoopAccountLifecycleNoticeStore(), mirrorDebt: debt)

        #expect(await session.signOut() == false)
        #expect(session.authState == .signedOut)
        #expect(debt.isOwed)
    }

    @Test("the retention wipe never runs for a sign-out that failed on the mirror")
    func failedMirrorDeleteRunsNoWipe() async throws {
        let store = StubbornTokenStore(tokens: makeSessionTokens(), failure: .deleteThrows)
        let session = SessionManager(tokenStore: store, refresher: StubTokenRefresher(), testIdentity: try makeIdentity())
        let wiped = WipeCounter()
        session.unsyncedRetentionWiper = { _ in
            wiped.calls += 1
            return nil
        }

        #expect(await session.signOut() == false)
        #expect(wiped.calls == 0)
        #expect(session.lastUnsyncedRetentionWarning == nil)
    }

    @Test("failClosed owes a surviving item, and the next restoration settles it first")
    func failClosedDebtIsSettledBeforeTheNextRestoration() async throws {
        let store = StubbornTokenStore(tokens: makeSessionTokens(), failure: .deleteThrows)
        let debt = InMemoryTokenMirrorDebtStore()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: false, tokens: nil),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(),
            tokenStore: store,
            sessionClient: client,
            sessionRecords: SessionEndRecords(notices: NoopAccountLifecycleNoticeStore(), mirrorDebt: debt)
        ))

        // Amplify holds no session, so restoration fails closed over the item.
        await session.restoreSession()
        #expect(session.authState == .signedOut)
        #expect(debt.isOwed)
        #expect(try store.load() != nil)

        store.failure = nil
        let fetchesBefore = await client.fetchCallCount
        await session.restoreSession()

        #expect(!debt.isOwed)
        #expect(try store.load() == nil)
        #expect(await client.fetchCallCount == fetchesBefore + 1, "a settled debt lets the restoration run")
    }

    @Test("a debt that still cannot settle keeps the app signed out without restoring from the item")
    func unsettledDebtBlocksRestoration() async throws {
        let tokens = makeSessionTokens()
        let store = StubbornTokenStore(tokens: tokens, failure: .deleteSilentlyKeepsItem)
        let debt = InMemoryTokenMirrorDebtStore()
        debt.record()
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: tokens),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(),
            tokenStore: store,
            sessionClient: client,
            sessionRecords: SessionEndRecords(notices: NoopAccountLifecycleNoticeStore(), mirrorDebt: debt)
        ))

        await session.restoreSession()

        #expect(session.authState == .signedOut)
        #expect(session.currentIdentity == nil)
        #expect(debt.isOwed)
        #expect(await client.fetchCallCount == 0)
    }

    @Test("a committed session replaces the surviving item, so it settles the debt")
    func commitSettlesTheDebt() async throws {
        let store = StubbornTokenStore(tokens: makeSessionTokens(marker: "stale"), failure: .deleteThrows)
        let debt = InMemoryTokenMirrorDebtStore()
        debt.record()
        let fresh = makeSessionTokens(marker: "fresh")
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: fresh),
            user: .init(userId: subjectA, username: "reader", email: nil)
        )
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(),
            tokenStore: store,
            sessionClient: client,
            sessionRecords: SessionEndRecords(notices: NoopAccountLifecycleNoticeStore(), mirrorDebt: debt)
        ))

        try await session.signIn(username: "reader@example.com", password: "password")

        #expect(!debt.isOwed)
        #expect(try store.load() == fresh)
    }

    @Test("ending a deleted account's session owes a surviving item")
    func deletedAccountSessionOwesASurvivingItem() async throws {
        let store = StubbornTokenStore(tokens: makeSessionTokens(), failure: .deleteThrows)
        let debt = InMemoryTokenMirrorDebtStore()
        let session = SessionManager(tokenStore: store, refresher: StubTokenRefresher(), testIdentity: try makeIdentity())
        session.sessionRecords = SessionEndRecords(notices: NoopAccountLifecycleNoticeStore(), mirrorDebt: debt)

        session.endSessionForDeletedAccount()

        #expect(session.authState == .signedOut)
        #expect(debt.isOwed)
    }

    @Test("a confirmed delete owes nothing on any path that ends a session")
    func confirmedDeleteOwesNothing() async throws {
        let debt = InMemoryTokenMirrorDebtStore()
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeSessionTokens()),
            refresher: StubTokenRefresher(),
            testIdentity: try makeIdentity()
        )
        session.sessionRecords = SessionEndRecords(notices: NoopAccountLifecycleNoticeStore(), mirrorDebt: debt)

        session.endSessionForDeletedAccount()

        #expect(!debt.isOwed)
    }

    @Test("the mirror debt survives a relaunch and is cleared by settling")
    func mirrorDebtIsDurable() throws {
        let defaults = try #require(UserDefaults(suiteName: "test.authkit.mirrordebt.\(UUID().uuidString)"))
        UserDefaultsTokenMirrorDebtStore(defaults: defaults).record()
        let relaunched = UserDefaultsTokenMirrorDebtStore(defaults: defaults)
        #expect(relaunched.isOwed)
        relaunched.settle()
        #expect(!UserDefaultsTokenMirrorDebtStore(defaults: defaults).isOwed)
    }

    @Test("production sessions carry the device records")
    func productionSessionCarriesDeviceRecords() {
        let session = SessionManager(authService: AuthService(
            config: makeAuthConfig(),
            tokenStore: InMemoryTokenStore()
        ))
        #expect(session.sessionRecords.mirrorDebt is UserDefaultsTokenMirrorDebtStore)
        #expect(session.sessionRecords.notices is UserDefaultsAccountLifecycleNoticeStore)
    }
}

/// How a Keychain delete can fail to remove the item.
enum MirrorDeleteFailure: CaseIterable, Sendable {
    case deleteThrows
    case deleteSilentlyKeepsItem
}

/// A token store whose `delete()` leaves the item readable.
final class StubbornTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: StoredTokens?
    private var deleteFailure: MirrorDeleteFailure?

    init(tokens: StoredTokens?, failure: MirrorDeleteFailure?) {
        self.tokens = tokens
        self.deleteFailure = failure
    }

    var failure: MirrorDeleteFailure? {
        get { lock.withLock { deleteFailure } }
        set { lock.withLock { deleteFailure = newValue } }
    }

    func save(_ tokens: StoredTokens) throws {
        lock.withLock { self.tokens = tokens }
    }

    func load() throws -> StoredTokens? {
        lock.withLock { tokens }
    }

    func delete() throws {
        try lock.withLock {
            switch deleteFailure {
            case .deleteThrows:
                throw PersistenceError.invalidTokenData
            case .deleteSilentlyKeepsItem:
                return
            case nil:
                tokens = nil
            }
        }
    }
}

@MainActor
final class InMemoryTokenMirrorDebtStore: TokenMirrorDebtStoring {
    private(set) var isOwed = false
    func record() { isOwed = true }
    func settle() { isOwed = false }
}

@MainActor
private final class WipeCounter {
    var calls = 0
}
