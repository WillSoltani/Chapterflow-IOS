import Testing
import Foundation
import SwiftData
@testable import SettingsFeature
import AuthKit
import CoreKit
import Persistence

// MARK: - A confirmed deletion is a fact, not a hope

/// Once the deployed route has answered `{ success: true }` the account is GONE.
/// Nothing after that point may quietly decide the deletion did not happen: the
/// device still holds the account's outbox, ledger, cache, notes and downloads,
/// and the sign-out wipe deliberately RETAINS most of them.
@Suite("Account deletion — a confirmed deletion is never abandoned")
struct AccountDeletionRaceTests {

    @Test("a sign-out racing the confirmed request still purges this device")
    @MainActor
    func racingSignOutDoesNotAbandonAConfirmedDeletion() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let context = container.mainContext
        let accountID = "settings-test-account"
        try seedAccountRows(context, accountID: accountID)

        let permit = SessionWorkPermit()
        let erasure = SpyAccountErasure(container: container)
        let notices = SpyLifecycleNoticeStore()
        var signedOut = false
        let model = try makeModel(
            repository: RacingSignOutRepository(quiescing: permit),
            accountID: accountID,
            erasure: erasure,
            notices: notices,
            suite: "test.settings.delete.race",
            permit: permit,
            onSignOut: { signedOut = true }
        )

        await model.confirmDelete()

        #expect(erasure.erasedAccountIDs == [accountID])
        #expect(try rowCount(context, accountID: accountID) == (0, 0))
        #expect(notices.recorded == [.deleted])
        #expect(signedOut)
        #expect(model.deletionStage != .idle)
    }

    @Test("an interrupted request is reported as unconfirmed, never as nothing attempted")
    @MainActor
    func interruptedRequestIsUnconfirmed() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let erasure = SpyAccountErasure(container: container)
        let model = try makeModel(
            repository: InterruptedRepository(),
            accountID: "settings-test-account",
            erasure: erasure,
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.interrupted"
        )

        await model.confirmDelete()

        guard case .blocked(let block) = model.deletionStage else {
            Issue.record("Expected a blocked stage, got \(model.deletionStage)")
            return
        }
        #expect(block == .unconfirmed(.offline))
        #expect(block.isRetryable)
        // Unknown is not confirmed: nothing local may be removed on this path.
        #expect(erasure.erasedAccountIDs.isEmpty)
    }

    @Test("the destructive control is never a silent no-op")
    @MainActor
    func inactivePermitIsNotSilence() async throws {
        let permit = SessionWorkPermit()
        permit.quiesce()
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: nil,
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.nopermit",
            permit: permit
        )

        await model.confirmDelete()

        #expect(model.deletionStage == .blocked(.signedOut))
        #expect(model.error?.code == "unauthenticated")
    }

    @Test("a sign-out racing a confirmed deactivation still ends the session")
    @MainActor
    func racingSignOutDoesNotAbandonAConfirmedDeactivation() async throws {
        let permit = SessionWorkPermit()
        let notices = SpyLifecycleNoticeStore()
        var signedOut = false
        let model = try makeModel(
            repository: RacingSignOutRepository(quiescing: permit),
            accountID: "settings-test-account",
            erasure: nil,
            notices: notices,
            suite: "test.settings.deactivate.race",
            permit: permit,
            onSignOut: { signedOut = true }
        )

        await model.confirmDeactivate()

        #expect(notices.recorded == [.deactivated])
        #expect(signedOut)
    }

    @Test("a confirmed deletion owes a purge before it starts, and settles it on a clean receipt")
    @MainActor
    func purgeDebtIsRecordedBeforeThePurgeAndSettledOnCompletion() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let log = DeletionActionLog()
        let debts = SpyPurgeDebtStore(log: log)
        let accountID = "settings-test-account"
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: accountID,
            erasure: SpyAccountErasure(container: container, log: log),
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.debt",
            quiesce: SpyAccountWorkQuiesce(log: log),
            debts: debts
        )

        await model.confirmDelete()

        // The debt is durable BEFORE the first local removal: a process death
        // between the two is exactly what it exists for.
        #expect(log.actions == ["owe", "quiesce", "erase", "settle"])
        #expect(debts.recorded.count == 1)
        #expect(debts.recorded.first?.accountID == accountID)
        #expect(debts.recorded.first?.storageNamespace
            == model.accountContext.storageNamespace)
        #expect(debts.settleCount == 1)
        #expect(debts.pending() == nil)
    }

    @Test("a confirmed deletion settles only its own storage namespace")
    @MainActor
    func aDeletionSettlesOnlyItsOwnNamespace() async throws {
        let suiteName = "test.settings.delete.only-own.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let debts: any AccountPurgeDebtStoring = UserDefaultsAccountPurgeDebtStore(defaults: suite)
        let older = AccountPurgeDebt(accountID: "previous-account", storageNamespace: "ns-previous")
        debts.record(older)
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let erasure = SpyAccountErasure(container: container)
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: erasure,
            notices: SpyLifecycleNoticeStore(),
            suite: suiteName,
            quiesce: RequeuePurgeDebt(store: debts, debt: older),
            debts: debts
        )

        await model.confirmDelete()

        #expect(erasure.erasedAccountIDs == [model.accountContext.accountID])
        #expect(debts.pendingDebts() == [older])
    }

    /// A single-slot store settles through the protocol default: when another
    /// account's debt holds the slot by the time this purge is measured, this
    /// deletion's settle must leave that debt owed.
    @Test("a confirmed deletion never settles another account's debt in a single-slot store")
    @MainActor
    func aDeletionNeverSettlesAnotherAccountsSingleSlotDebt() async throws {
        let debts = SpyPurgeDebtStore()
        let other = AccountPurgeDebt(accountID: "previous-account", storageNamespace: "ns-previous")
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let erasure = SpyAccountErasure(container: container)
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: erasure,
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.single-slot-other",
            quiesce: RequeuePurgeDebt(store: debts, debt: other),
            debts: debts
        )

        await model.confirmDelete()

        #expect(erasure.erasedAccountIDs == [model.accountContext.accountID])
        #expect(debts.recorded.first?.storageNamespace == model.accountContext.storageNamespace)
        #expect(debts.settleCount == 0)
        #expect(debts.pending() == other)
    }

    /// The older debt is recorded again while this deletion waits for its writers.
    @MainActor
    private struct RequeuePurgeDebt: AccountWorkQuiescing {
        let store: any AccountPurgeDebtStoring
        let debt: AccountPurgeDebt

        func quiesceAccountWork() async {
            store.record(debt)
        }
    }

    @Test("a purge that could not finish stays owed for the next launch")
    @MainActor
    func partialPurgeKeepsTheDebt() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let debts = SpyPurgeDebtStore()
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: SpyAccountErasure(container: container, failedStores: [.downloads]),
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.debtpartial",
            debts: debts
        )

        await model.confirmDelete()

        #expect(debts.settleCount == 0)
        #expect(debts.pending()?.accountID == "settings-test-account")
    }

    @Test("a deletion that never happened owes nothing")
    @MainActor
    func blockedDeletionOwesNoPurge() async throws {
        let repo = FakeSettingsRepository()
        repo.failure = .reauthRequired
        let debts = SpyPurgeDebtStore()
        let model = try makeModel(
            repository: repo,
            accountID: "settings-test-account",
            erasure: nil,
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.debtnone",
            debts: debts
        )

        await model.confirmDelete()

        #expect(debts.recorded.isEmpty)
        #expect(debts.pending() == nil)
    }

    /// A deleted account's session must be ended by the teardown that cannot
    /// resume it, not by the reversible sign-out.
    @Test("a confirmed deletion ends the session through the deleted-account teardown")
    @MainActor
    func confirmedDeletionUsesTheDeletedAccountTeardown() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        var plainSignOuts = 0
        var deletedTeardowns = 0
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: SpyAccountErasure(container: container),
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.teardown",
            onSignOut: { plainSignOuts += 1 },
            onAccountDeleted: { deletedTeardowns += 1 }
        )

        await model.confirmDelete()

        #expect(deletedTeardowns == 1)
        #expect(plainSignOuts == 0)
    }
}
