import AuthKit
import Foundation
import Persistence

// MARK: - AccountPurgeDebtSettling

/// Finishes a local purge that a server-confirmed account deletion owed but did
/// not complete, and remembers, for the rest of this launch, which account it
/// was owed for.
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
    /// What this launch's settlement found and measured. `nil` when nothing
    /// was owed, or before ``settleOwedPurge()`` has finished.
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

/// The production settlement: reads the device-level debt, removes everything
/// the recorded namespace owns, and clears the debt only when a re-read finds
/// the device clear of it.
@MainActor
final class LiveAccountPurgeDebtSettlement: AccountPurgeDebtSettling {
    private let debts: any AccountPurgeDebtStoring
    private let purge: AccountStoragePurge
    private var attempt: Task<AccountPurgeLaunchOutcome?, Never>?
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
            _ = await attempt.value
            return
        }
        let task = Task { @MainActor [weak self, debts, purge] () -> AccountPurgeLaunchOutcome? in
            guard let debt = debts.pending() else { return nil }
            // Settled on a measurement, never on the calls having run: a
            // namespace that could not be removed keeps its debt, and the next
            // launch tries again rather than forgetting it. The staged captures
            // the policy keeps are not the account's stores, so they are read
            // beside the answer and never hold the debt open.
            let settled = await purge.purge(
                storageNamespace: debt.storageNamespace,
                accountID: debt.accountID
            )
            if settled { debts.settle() }
            let outcome = AccountPurgeLaunchOutcome(
                accountID: debt.accountID,
                settled: settled,
                unattributedCaptureResidue: purge.unattributedCaptureResidue()
            )
            // Published by the attempt itself, so every caller that waited on
            // it reads the same outcome the moment it resumes.
            self?.launchOutcome = outcome
            return outcome
        }
        attempt = task
        _ = await task.value
    }

    func owesPurge(forAccountID accountID: String) -> Bool {
        debts.pending()?.accountID == accountID || launchOutcome?.accountID == accountID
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
