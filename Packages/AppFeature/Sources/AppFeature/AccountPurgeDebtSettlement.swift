import AuthKit
import Foundation
import Persistence

// MARK: - AccountPurgeDebtSettling

/// Finishes pending local purges for server-confirmed account deletions and
/// remembers which accounts were owed a purge for the rest of this launch.
///
/// The deletion itself is irreversible the moment the deployed route answers;
/// the purge that follows can still be cut short by a process death, a store
/// that refused, or a download manager that had already been torn down. Without
/// this, that account's rows, notes and downloaded audio stay on the device for
/// good — for an account the user was told was deleted.
///
/// The memory is what keeps the deleted account closed (LAUNCH-PURGE, CL-027).
/// `session.configure()` starts restoring the last session before the launch
/// task settles the debt, so the restored identity can be the deleted account
/// in either order: still `.unknown` when the purge runs, or already
/// `.signedIn` before it. ``owesPurge(forAccountID:)`` answers for both: a debt
/// still owed, or one this launch found.
@MainActor
protocol AccountPurgeDebtSettling: Sendable {
    /// Completes any owed purge, once per launch: a second call waits for the
    /// first attempt and runs nothing new. Does nothing when nothing is owed.
    func settleOwedPurge() async
    /// The outcome for the most recently recorded debt this launch measured.
    /// `nil` when nothing was owed or while settlement is still running.
    var launchOutcome: AccountPurgeLaunchOutcome? { get }
    /// Whether `accountID` is a deleted account on this device: a purge is
    /// still owed for it, or this launch found one. No scope may open for it.
    func owesPurge(forAccountID accountID: String) -> Bool
    /// Records the purge a server-reported deletion owes, BEFORE any teardown
    /// (REMOTE-DELETE, CL-026). The next launch settles it.
    func recordDebt(_ debt: AccountPurgeDebt)
}

/// What one launch's settlement found and what the purge measured.
struct AccountPurgeLaunchOutcome: Sendable, Equatable {
    /// The deleted account the debt was owed for.
    let accountID: String
    /// Every store the account owns was measured gone, and the debt is settled.
    /// `false` keeps the debt for the next launch.
    let settled: Bool
    /// The staged captures still in the App Group that might have been the
    /// account's (CL-029). `nil` is unknown, never zero.
    let unattributedCaptureResidue: Int?

    /// The deletion notice this outcome earns: "removed" only when the stores
    /// were measured gone and no residue was found or left unread.
    var notice: AccountLifecycleNotice {
        .deletion(isComplete: settled && unattributedCaptureResidue == 0)
    }
}

/// Attempts every device-level debt and clears each namespace only after
/// measuring its own stores clear.
@MainActor
final class LiveAccountPurgeDebtSettlement: AccountPurgeDebtSettling {
    private let debts: any AccountPurgeDebtStoring
    private let purge: AccountStoragePurge
    private var attempt: Task<Void, Never>?
    private var launchOutcomes: [AccountPurgeLaunchOutcome] = []
    private(set) var launchOutcome: AccountPurgeLaunchOutcome?

    init(
        debts: any AccountPurgeDebtStoring = UserDefaultsAccountPurgeDebtStore(),
        purge: AccountStoragePurge = AccountStoragePurge()
    ) {
        self.debts = debts
        self.purge = purge
    }

    func settleOwedPurge() async {
        if let attempt {
            await attempt.value
            return
        }
        let task = Task { @MainActor [weak self, debts, purge] in
            for debt in debts.pendingDebts() {
                // Each namespace keeps its debt until its own stores are
                // measured clear. Staged captures retained by policy are
                // reported in the notice and do not hold the debt open.
                let settled = await purge.purge(
                    storageNamespace: debt.storageNamespace,
                    accountID: debt.accountID
                )
                let outcome = AccountPurgeLaunchOutcome(
                    accountID: debt.accountID,
                    settled: settled,
                    unattributedCaptureResidue: purge.unattributedCaptureResidue()
                )
                self?.launchOutcomes.append(outcome)
                if settled { debts.settle(storageNamespace: debt.storageNamespace) }
            }
            // Every waiter sees the same newest outcome when it resumes.
            self?.launchOutcome = self?.launchOutcomes.last
        }
        attempt = task
        await task.value
    }

    func owesPurge(forAccountID accountID: String) -> Bool {
        launchOutcomes.contains { $0.accountID == accountID }
            || debts.pendingDebts().contains { $0.accountID == accountID }
    }

    func recordDebt(_ debt: AccountPurgeDebt) {
        debts.record(debt)
    }
}

/// Settles nothing. For tests and previews with no device-level state.
@MainActor
struct NoopAccountPurgeDebtSettlement: AccountPurgeDebtSettling {
    func settleOwedPurge() async {}
    var launchOutcome: AccountPurgeLaunchOutcome? { nil }
    func owesPurge(forAccountID accountID: String) -> Bool { false }
    func recordDebt(_ debt: AccountPurgeDebt) {}
}
