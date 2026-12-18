import Testing
import Foundation
@testable import AuthKit
import Persistence

@Suite("Account lifecycle notice")
@MainActor
struct AccountLifecycleNoticeTests {

    private func defaults(_ name: String) throws -> UserDefaults {
        let store = try #require(UserDefaults(suiteName: "test.authkit.\(name).\(UUID().uuidString)"))
        return store
    }

    @Test("a recorded notice is delivered exactly once")
    func noticeIsTakeOnce() throws {
        let store = UserDefaultsAccountLifecycleNoticeStore(defaults: try defaults("takeonce"))
        #expect(store.takePending() == nil)
        store.record(.deleted)
        #expect(store.takePending() == .deleted)
        // A confirmation that came back on a later launch would be describing
        // something that already finished.
        #expect(store.takePending() == nil)
    }

    @Test("deletion and deactivation are told apart")
    func noticesAreDistinct() throws {
        let store = UserDefaultsAccountLifecycleNoticeStore(defaults: try defaults("distinct"))
        store.record(.deactivated)
        #expect(store.takePending() == .deactivated)
        #expect(AccountLifecycleNotice.deleted.message != AccountLifecycleNotice.deactivated.message)
        #expect(AccountLifecycleNotice.deactivated.message.contains("Sign in again"))
    }

    /// The terminal surface of the delete flow is this banner, not the sheet:
    /// sign-out tears the sheet down within a frame of it committing its receipt.
    /// A partial purge that does not cross this boundary is silently upgraded to
    /// a clean confirmation — including the all-stores-failed receipt a build
    /// with no erasure wired produces.
    @Test("an incomplete purge crosses the sign-out boundary as an incomplete purge")
    func partialDeletionIsCarriedAcrossTheBoundary() throws {
        #expect(AccountLifecycleNotice.deletion(isComplete: true) == .deleted)
        #expect(AccountLifecycleNotice.deletion(isComplete: false) == .deletedWithDataRemaining)

        let store = UserDefaultsAccountLifecycleNoticeStore(defaults: try defaults("partial"))
        store.record(.deletion(isComplete: false))
        #expect(store.takePending() == .deletedWithDataRemaining)
        #expect(store.takePending() == nil)

        let partial = AccountLifecycleNotice.deletedWithDataRemaining.message
        #expect(partial.contains("could not be removed"))
        #expect(partial.contains("deleting the app"))
        #expect(partial != AccountLifecycleNotice.deleted.message)
        // A complete purge still gets to say the device is clear.
        #expect(!AccountLifecycleNotice.deleted.message.contains("could not be removed"))
        #expect(AccountLifecycleNotice.deleted.message.contains("removed from this device"))
    }

    @Test("every notice says which lifecycle change happened")
    func everyNoticeIsDistinct() {
        let messages = AccountLifecycleNotice.allCases.map(\.message)
        #expect(Set(messages).count == AccountLifecycleNotice.allCases.count)
        #expect(messages.allSatisfy { !$0.isEmpty })
    }

    @Test("an unrecognised stored value is cleared rather than shown")
    func unknownValueIsNotANotice() throws {
        let store = try defaults("unknown")
        store.set("something-a-later-build-wrote", forKey: UserDefaultsAccountLifecycleNoticeStore.key)
        let notices = UserDefaultsAccountLifecycleNoticeStore(defaults: store)
        #expect(notices.takePending() == nil)
        #expect(store.string(forKey: UserDefaultsAccountLifecycleNoticeStore.key) == nil)
    }

    @Test("the no-op store records nothing and has nothing pending")
    func noopStoreIsInert() {
        let store = NoopAccountLifecycleNoticeStore()
        store.record(.deleted)
        #expect(store.takePending() == nil)
    }

    @Test("the entry surface takes the pending notice once, at construction")
    func authFlowModelTakesTheNoticeOnce() throws {
        let store = UserDefaultsAccountLifecycleNoticeStore(defaults: try defaults("authflow"))
        store.record(.deleted)

        let service = previewAuthService()
        let first = AuthFlowModel(
            authService: service,
            sessionManager: SessionManager(tokenStore: InMemoryTokenStore()),
            lifecycleNoticeStore: store
        )
        #expect(first.lifecycleNotice == .deleted)
        first.dismissLifecycleNotice()
        #expect(first.lifecycleNotice == nil)

        let second = AuthFlowModel(
            authService: service,
            sessionManager: SessionManager(tokenStore: InMemoryTokenStore()),
            lifecycleNoticeStore: store
        )
        #expect(second.lifecycleNotice == nil)
    }
}

// MARK: - Purge debt

/// The durable record of a purge a confirmed deletion still owes.
///
/// The deletion is irreversible the moment the deployed route answers, but the
/// purge that follows can be cut short — a process death, a store that threw, a
/// download manager already torn down. Without this the account's rows, notes
/// and downloaded audio stay on the device permanently, for an account the user
/// was told was deleted.
@Suite("Account purge debt")
@MainActor
struct AccountPurgeDebtTests {

    private func defaults(_ name: String) throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "test.authkit.purgedebt.\(name).\(UUID().uuidString)"))
    }

    @Test("a debt survives until it is settled, and is not take-once")
    func debtIsNotTakeOnce() throws {
        let suite = try defaults("survives")
        let store = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        #expect(store.pending() == nil)

        let debt = AccountPurgeDebt(accountID: "account-a", storageNamespace: "account-v1-abc")
        store.record(debt)
        // Unlike the notice, reading it must not consume it: a launch that reads
        // the debt and then fails to complete the purge still owes it.
        #expect(store.pending() == debt)
        #expect(store.pending() == debt)

        store.settle()
        #expect(store.pending() == nil)
    }

    @Test("a debt outlives a store instance, as a relaunch requires")
    func debtIsDurableAcrossInstances() throws {
        let suite = try defaults("durable")
        UserDefaultsAccountPurgeDebtStore(defaults: suite).record(
            AccountPurgeDebt(accountID: "account-a", storageNamespace: "account-v1-abc")
        )
        let later = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        #expect(later.pending()?.storageNamespace == "account-v1-abc")
    }

    @Test("two accounts keep independent purge debts under the same device key")
    func twoAccountsDebtsAreBothKept() throws {
        let suite = try defaults("two-accounts")
        defer { suite.removeObject(forKey: UserDefaultsAccountPurgeDebtStore.key) }
        let store: any AccountPurgeDebtStoring = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        let first = AccountPurgeDebt(accountID: "a", storageNamespace: "ns-a")
        let second = AccountPurgeDebt(accountID: "b", storageNamespace: "ns-b")

        store.record(first)
        store.record(second)

        let reopened: any AccountPurgeDebtStoring = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        #expect(reopened.pendingDebts() == [first, second])
        #expect(reopened.pending() == second)
        reopened.record(first)
        #expect(reopened.pendingDebts() == [second, first])
        reopened.settle(storageNamespace: "absent")
        #expect(reopened.pendingDebts() == [second, first])
        reopened.settle(storageNamespace: second.storageNamespace)
        #expect(reopened.pendingDebts() == [first])
        reopened.settle(storageNamespace: first.storageNamespace)
        #expect(reopened.pendingDebts().isEmpty)
    }

    @Test("a single-object debt written by the base build is still owed")
    func aDebtRecordedByTheBaseBuildIsStillOwed() throws {
        let suite = try defaults("legacy")
        defer { suite.removeObject(forKey: UserDefaultsAccountPurgeDebtStore.key) }
        suite.set(
            Data(#"{"accountID":"a","storageNamespace":"ns-a"}"#.utf8),
            forKey: UserDefaultsAccountPurgeDebtStore.key
        )
        let store: any AccountPurgeDebtStoring = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        let legacy = AccountPurgeDebt(accountID: "a", storageNamespace: "ns-a")
        let newer = AccountPurgeDebt(accountID: "b", storageNamespace: "ns-b")

        #expect(store.pendingDebts() == [legacy])
        store.record(newer)
        #expect(store.pendingDebts() == [legacy, newer])
        store.settle(storageNamespace: newer.storageNamespace)
        #expect(store.pendingDebts() == [legacy])
    }

    @Test("the single-debt settle clears only the newest debt, never another account's")
    func singleDebtSettleClearsOnlyTheNewest() throws {
        let suite = try defaults("settle-newest")
        defer { suite.removeObject(forKey: UserDefaultsAccountPurgeDebtStore.key) }
        let store: any AccountPurgeDebtStoring = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        let older = AccountPurgeDebt(accountID: "a", storageNamespace: "ns-a")
        let newer = AccountPurgeDebt(accountID: "b", storageNamespace: "ns-b")
        store.record(older)
        store.record(newer)

        store.settle()

        #expect(store.pendingDebts() == [older])
        #expect(UserDefaultsAccountPurgeDebtStore(defaults: suite).pendingDebts() == [older])
    }

    /// Single-slot conformers (the existing doubles) reach the namespace settle
    /// through the protocol default; it must leave another account's debt owed.
    @Test("the default namespace settle leaves a single-slot store's other debt owed")
    func defaultNamespaceSettleLeavesAnotherAccountsDebt() {
        let store = SingleSlotPurgeDebtStore()
        let owed = AccountPurgeDebt(accountID: "a", storageNamespace: "ns-a")
        store.record(owed)
        #expect(store.pendingDebts() == [owed])

        store.settle(storageNamespace: "ns-b")

        #expect(store.pending() == owed)
        #expect(store.settleCount == 0)

        store.settle(storageNamespace: owed.storageNamespace)

        #expect(store.pending() == nil)
        #expect(store.settleCount == 1)
    }

    @Test("a value this build cannot read is cleared rather than wedging every launch")
    func unreadableDebtIsCleared() throws {
        let suite = try defaults("unreadable")
        suite.set(Data("not a debt".utf8), forKey: UserDefaultsAccountPurgeDebtStore.key)
        let store = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        #expect(store.pending() == nil)
        #expect(suite.data(forKey: UserDefaultsAccountPurgeDebtStore.key) == nil)
    }

    @Test("the debt key is device-level, so the purge it tracks cannot erase it")
    func debtKeyIsNotAccountScoped() {
        // An `account.<namespace>.` key would be swept by the very purge whose
        // completion this records.
        #expect(!UserDefaultsAccountPurgeDebtStore.key.hasPrefix("account."))
        #expect(UserDefaultsAccountPurgeDebtStore.key
            != UserDefaultsAccountLifecycleNoticeStore.key)
    }

    @Test("the no-op store owes nothing")
    func noopDebtStoreIsInert() {
        let store = NoopAccountPurgeDebtStore()
        store.record(AccountPurgeDebt(accountID: "a", storageNamespace: "n"))
        #expect(store.pending() == nil)
    }

    /// `signOut()` restores `authState` to `.signedIn` when the provider's local
    /// sign-out fails — correct for a reversible sign-out, wrong for an account
    /// the server has deleted: the app would stay signed in to it and the
    /// signed-out entry surface that carries the deletion notice, constructed
    /// only from `.signedOut`, would never be reached.
    @Test("ending a deleted account's session is local, unconditional and clears the mirror")
    func deletedAccountSessionEndsUnconditionally() async throws {
        let identity = try #require(SessionIdentity(
            subject: "account-a", username: "Reader", email: nil, source: .cognitoUserPool
        ))
        let tokenStore = InMemoryTokenStore(tokens: StoredTokens(
            idToken: "id-a",
            accessToken: "access-a",
            refreshToken: "refresh-a",
            expiresAt: Date().addingTimeInterval(3_600)
        ))
        let session = SessionManager(
            tokenStore: tokenStore,
            hermeticIdentity: identity,
            hermeticSignOut: { false }
        )

        #expect(await session.signOut() == false)
        // The reversible path handed the session back, as it is meant to.
        #expect(session.authState == .signedIn(identity))

        session.endSessionForDeletedAccount()

        #expect(session.authState == .signedOut)
        #expect(session.currentIdentity == nil)
        #expect(try tokenStore.load() == nil)
    }
}

/// A store with one slot and no namespace settle of its own, so the protocol
/// default is what the namespace settle runs.
@MainActor
private final class SingleSlotPurgeDebtStore: AccountPurgeDebtStoring {
    private var debt: AccountPurgeDebt?
    private(set) var settleCount = 0
    func record(_ debt: AccountPurgeDebt) { self.debt = debt }
    func pending() -> AccountPurgeDebt? { debt }
    func settle() {
        settleCount += 1
        debt = nil
    }
}
