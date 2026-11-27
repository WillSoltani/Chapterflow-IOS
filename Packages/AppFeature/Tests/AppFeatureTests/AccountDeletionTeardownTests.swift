import AuthKit
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

/// WP-ACCOUNT-02 — what has to be true of the session AFTER the server has
/// confirmed a deletion.
@Suite("Account deletion — session teardown")
@MainActor
struct AccountDeletionTeardownTests {

    /// `signOut()` hands the session back when the provider's LOCAL sign-out
    /// fails: it resumes the scope, resumes the work permit, re-arms Spotlight
    /// indexing and restores `authState` to `.signedIn`. For an account the
    /// server has DELETED that is the wrong answer twice over — the app resumes
    /// posting for an account that no longer exists, and the signed-out entry
    /// surface that carries the deletion notice is never constructed, so the
    /// only thing the user is shown is a generic "sign out failed".
    @Test("a failed local sign-out after a confirmed deletion still ends the session")
    func failedLocalSignOutAfterDeletionEndsTheSession() async throws {
        let identity = try #require(SessionIdentity(
            subject: "account-a", username: "Reader", email: nil, source: .cognitoUserPool
        ))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: StoredTokens(
                idToken: "id-a",
                accessToken: "access-a",
                refreshToken: "refresh-a",
                expiresAt: Date().addingTimeInterval(3_600)
            )),
            hermeticIdentity: identity,
            hermeticSignOut: { false }
        )
        let model = makeTestAppModel(session: session, scopeBuilder: { context in
            SessionScope(context: context)
        })
        await model.reconcileCurrentSession()
        let scope = try #require(model.activeSessionScope)

        await model.signOutAfterAccountDeletion()

        #expect(model.activeSessionScope == nil)
        #expect(scope.permit.currentState() == .invalidated)
        #expect(session.authState == .signedOut)
        #expect(!model.showsSignOutFailure)
    }

    /// The ordinary sign-out must keep its reversible behaviour: this package
    /// deliberately does NOT make every failed sign-out unrecoverable.
    @Test("an ordinary failed sign-out still resumes the scope and says so")
    func failedOrdinarySignOutStillResumes() async throws {
        let identity = try #require(SessionIdentity(
            subject: "account-b", username: "Reader", email: nil, source: .cognitoUserPool
        ))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: StoredTokens(
                idToken: "id-b",
                accessToken: "access-b",
                refreshToken: "refresh-b",
                expiresAt: Date().addingTimeInterval(3_600)
            )),
            hermeticIdentity: identity,
            hermeticSignOut: { false }
        )
        let model = makeTestAppModel(session: session, scopeBuilder: { context in
            SessionScope(context: context)
        })
        await model.reconcileCurrentSession()
        let scope = try #require(model.activeSessionScope)

        await model.signOut()

        #expect(model.activeSessionScope === scope)
        #expect(scope.permit.currentState() == .active)
        #expect(model.showsSignOutFailure)
    }

    /// A purge owed by an interrupted deletion is completed on the next launch,
    /// and the debt is cleared only by a purge that measured the device clear.
    @Test("an owed purge is settled at launch, and an unfinished one is kept")
    func owedPurgeIsSettledAtLaunch() async throws {
        let debts = InMemoryPurgeDebtStore()
        debts.record(AccountPurgeDebt(accountID: "a", storageNamespace: "account-v1-settle"))
        let root = FileManager.default.temporaryDirectory
            .appending(path: "cf-owed-purge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let namespaceRoot = root.appending(path: "account-v1-settle", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: namespaceRoot, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: namespaceRoot.appending(path: "segment.m4a"))
        let suite = try #require(UserDefaults(suiteName: "test.appfeature.owedpurge.\(UUID().uuidString)"))
        suite.set("sepia", forKey: "account.account-v1-settle.readerTheme")

        // Hermetic: a launch-path test must not erase the developer's real
        // App Group. What the App Group purge itself does is proved in
        // `PersistenceTests.AppGroupAccountErasureTests`.
        let appGroup = try makeHermeticAppGroupPurge()
        let settlement = LiveAccountPurgeDebtSettlement(
            debts: debts,
            purge: AccountStoragePurge(
                accountsRoot: root, defaultsSuites: [suite], appGroup: appGroup.purge
            )
        )
        await settlement.settleOwedPurge()

        #expect(!FileManager.default.fileExists(atPath: namespaceRoot.path(percentEncoded: false)))
        #expect(suite.string(forKey: "account.account-v1-settle.readerTheme") == nil)
        #expect(debts.pending() == nil)

        // A debt whose storage cannot be removed stays owed for the next launch.
        let stubborn = InMemoryPurgeDebtStore()
        stubborn.record(AccountPurgeDebt(accountID: "a", storageNamespace: "not a namespace"))
        await LiveAccountPurgeDebtSettlement(
            debts: stubborn,
            purge: AccountStoragePurge(
                accountsRoot: root, defaultsSuites: [suite], appGroup: appGroup.purge
            )
        ).settleOwedPurge()
        #expect(stubborn.pending() != nil)
        appGroup.tearDown()
    }

    @Test("launch settles each account using that account's own purge measurement")
    func eachOwedPurgeIsSettledByItsOwnMeasurement() async throws {
        let suiteName = "test.appfeature.owedpurge.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let debts: any AccountPurgeDebtStoring = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        let clearable = AccountPurgeDebt(accountID: "a", storageNamespace: "account-v1-clearable")
        let stubborn = AccountPurgeDebt(accountID: "b", storageNamespace: "not a namespace")
        debts.record(clearable)
        debts.record(stubborn)

        let root = FileManager.default.temporaryDirectory
            .appending(path: "cf-owed-purge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let namespaceRoot = root.appending(path: clearable.storageNamespace, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: namespaceRoot, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: namespaceRoot.appending(path: "segment.m4a"))
        let appGroup = try makeHermeticAppGroupPurge()
        defer { appGroup.tearDown() }
        let settlement = LiveAccountPurgeDebtSettlement(
            debts: debts,
            purge: AccountStoragePurge(accountsRoot: root, defaultsSuites: [suite], appGroup: appGroup.purge)
        )

        #expect(settlement.owesPurge(forAccountID: clearable.accountID))
        #expect(settlement.owesPurge(forAccountID: stubborn.accountID))
        await settlement.settleOwedPurge()

        #expect(!FileManager.default.fileExists(atPath: namespaceRoot.path))
        #expect(debts.pendingDebts() == [stubborn])
        #expect(settlement.owesPurge(forAccountID: clearable.accountID))
        #expect(settlement.owesPurge(forAccountID: stubborn.accountID))
        #expect(!settlement.owesPurge(forAccountID: "unrelated"))
        #expect(settlement.launchOutcome?.accountID == stubborn.accountID)
        #expect(settlement.launchOutcome?.settled == false)
    }

    /// A single-slot store settles through the protocol default. If a newer
    /// debt takes the slot while the launch purge runs, the purge's own
    /// measurement settles only the debt it measured.
    @Test("launch never settles a debt it did not measure, even in a single-slot store")
    func launchNeverSettlesADebtItDidNotMeasure() async throws {
        let owed = AccountPurgeDebt(accountID: "a", storageNamespace: "account-v1-measured")
        let arriving = AccountPurgeDebt(accountID: "b", storageNamespace: "account-v1-arriving")
        let debts = SlotTakenDuringPurgeStore(owed: owed, arriving: arriving)
        let suiteName = "test.appfeature.slottaken.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let root = FileManager.default.temporaryDirectory
            .appending(path: "cf-slot-taken-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let namespaceRoot = root.appending(path: owed.storageNamespace, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: namespaceRoot, withIntermediateDirectories: true)
        let appGroup = try makeHermeticAppGroupPurge()
        defer { appGroup.tearDown() }

        await LiveAccountPurgeDebtSettlement(
            debts: debts,
            purge: AccountStoragePurge(accountsRoot: root, defaultsSuites: [suite], appGroup: appGroup.purge)
        ).settleOwedPurge()

        #expect(!FileManager.default.fileExists(atPath: namespaceRoot.path))
        #expect(debts.settleCount == 0)
        #expect(debts.pending() == arriving)
    }

    /// One App Group that belongs to this test: its own suite, its own
    /// container directory and its own publisher.
    @MainActor
    private func makeHermeticAppGroupPurge(
        _ label: String = #function
    ) throws -> (purge: AppGroupAccountPurge, tearDown: @MainActor () -> Void) {
        let id = "\(label.prefix(while: { $0 != "(" }))-\(UUID().uuidString)"
        let suiteName = "test.appfeature.appgroup.\(id)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        let container = FileManager.default.temporaryDirectory
            .appending(path: "cf-appfeature-appgroup-\(id)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let purge = AppGroupAccountPurge(
            sharedState: SharedStateWriter(suiteName: suiteName, debounceInterval: 0),
            staging: suite,
            containerRoot: container,
            widgets: NoopWidgetSurfaceRefresh()
        )
        return (purge, {
            suite.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: container)
        })
    }

    /// The settlement is only worth writing if the launch path runs it, and runs
    /// it before any session scope can open the store it is about to remove.
    @Test("the composition root settles an owed purge before reconciling the session")
    func compositionRootSettlesTheOwedPurgeFirst() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appending(path: "Sources/AppFeature/AppModel.swift"),
            encoding: .utf8
        )
        let settle = "owedPurge.settle" + "OwedPurge()"
        let reconcile = "sessionCoordinator.reconcile" + "CurrentSession()"
        let settleIndex = try #require(source.range(of: settle))
        let reconcileIndex = try #require(source.range(of: reconcile, options: .backwards))
        #expect(settleIndex.lowerBound < reconcileIndex.lowerBound)
        // And the settings model is handed the teardown that cannot resume.
        let deletedTeardown = "onAccountDeleted: { [weak model] in await model?.signOut" + "AfterAccountDeletion() }"
        #expect(source.contains(deletedTeardown))
    }
}

/// A purge-debt store with no device state, so the settlement's own ordering is
/// what the tests above observe.
@MainActor
final class InMemoryPurgeDebtStore: AccountPurgeDebtStoring {
    private var debt: AccountPurgeDebt?
    func record(_ debt: AccountPurgeDebt) { self.debt = debt }
    func pending() -> AccountPurgeDebt? { debt }
    func settle() { debt = nil }
}

/// One slot, holding `owed` until the settlement first reads it; from then on
/// it holds `arriving`, as if a newer debt were recorded while the purge ran.
@MainActor
final class SlotTakenDuringPurgeStore: AccountPurgeDebtStoring {
    private var debt: AccountPurgeDebt?
    private var arriving: AccountPurgeDebt?
    private(set) var settleCount = 0

    init(owed: AccountPurgeDebt, arriving: AccountPurgeDebt) {
        self.debt = owed
        self.arriving = arriving
    }

    func record(_ debt: AccountPurgeDebt) { self.debt = debt }

    func pending() -> AccountPurgeDebt? {
        let current = debt
        if let arriving {
            debt = arriving
            self.arriving = nil
        }
        return current
    }

    func settle() {
        settleCount += 1
        debt = nil
    }
}
