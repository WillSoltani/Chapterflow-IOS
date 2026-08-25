import AuthKit
import Foundation
import Persistence

// MARK: - AccountPurgeDebtSettling

/// Finishes a local purge that a server-confirmed account deletion owed but did
/// not complete.
///
/// The deletion itself is irreversible the moment the deployed route answers;
/// the purge that follows can still be cut short by a process death, a store
/// that refused, or a download manager that had already been torn down. Without
/// this, that account's rows, notes and downloaded audio stay on the device for
/// good — for an account the user was told was deleted.
@MainActor
protocol AccountPurgeDebtSettling: Sendable {
    /// Completes any owed purge. Safe to call on every launch; does nothing
    /// when nothing is owed.
    func settleOwedPurge() async
}

/// The production settlement: reads the device-level debt, removes everything
/// the recorded namespace owns, and clears the debt only when a re-read finds
/// the device clear of it.
@MainActor
struct LiveAccountPurgeDebtSettlement: AccountPurgeDebtSettling {
    private let debts: any AccountPurgeDebtStoring
    private let purge: AccountStoragePurge

    init(
        debts: any AccountPurgeDebtStoring = UserDefaultsAccountPurgeDebtStore(),
        purge: AccountStoragePurge = AccountStoragePurge()
    ) {
        self.debts = debts
        self.purge = purge
    }

    func settleOwedPurge() async {
        guard let debt = debts.pending() else { return }
        // Settled on a measurement, never on the calls having run: a namespace
        // that could not be removed keeps its debt, and the next launch tries
        // again rather than forgetting it.
        if await purge.purge(
            storageNamespace: debt.storageNamespace,
            accountID: debt.accountID
        ) {
            debts.settle()
        }
    }
}

/// Settles nothing. For tests and previews with no device-level state.
@MainActor
struct NoopAccountPurgeDebtSettlement: AccountPurgeDebtSettling {
    func settleOwedPurge() async {}
}
