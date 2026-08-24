import Foundation
import AuthKit
import CoreKit
import Persistence

// MARK: - Account deletion

extension SettingsModel {

    /// Measures what the user is about to lose, before they are asked to confirm.
    ///
    /// Runs when the confirmation surface opens. Nothing here is destructive and
    /// nothing is inferred: a store that cannot be read reports `nil`, which the
    /// surface renders as "we could not check", never as "nothing".
    public func prepareDeletion() async {
        guard let ticket = try? workPermit.begin() else { return }
        let accountID = accountContext.accountID
        let unsynced = accountErasure?.unsyncedWriteCount(accountID: accountID)
        var bookCount: Int?
        var bytes: Int64?
        if let provider = downloadInfoProvider {
            let books = await provider.storedDownloads(userId: accountID)
            bookCount = books.count
            bytes = books.reduce(Int64(0)) { $0 + $1.totalBytes }
        }
        try? workPermit.commit(ticket) {
            deletionStage = .idle
            deletionDisclosure = AccountDeletionDisclosure(
                unsyncedWriteCount: unsynced,
                downloadedBookCount: bookCount,
                downloadedBytes: bytes
            )
        }
    }

    /// Deletes the account: server first, then this device, in that order only.
    ///
    /// The local purge runs solely on a server-confirmed deletion. On any other
    /// outcome — a stale sign-in, an unreachable server, a refusal — nothing is
    /// purged, the session stays signed in, and the user is told which of those
    /// happened along with a retry where one is honest.
    public func confirmDelete() async {
        guard !isDangerousOperationInProgress else { return }
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) {
            isDangerousOperationInProgress = true
            deletionStage = .requesting
            error = nil
        }
        defer {
            try? workPermit.commit(ticket) {
                isDangerousOperationInProgress = false
            }
        }

        do {
            // Server first. This returns only when the deployed route answered
            // `{ success: true }`; every other answer throws.
            try await repository.deleteAccount()
            try workPermit.validate(ticket)
        } catch is CancellationError {
            try? workPermit.commit(ticket) { deletionStage = .idle }
            return
        } catch {
            let appError = (error as? AppError) ?? .offline
            try? workPermit.commit(ticket) {
                deletionStage = .blocked(.from(appError))
                self.error = appError
            }
            return
        }

        // Confirmed. Stop this account's background writers before anything is
        // removed, and wait for them: a sync drain already in flight would
        // otherwise POST for an account the server has just deleted and write
        // its acknowledgement rows back into the store the purge is about to
        // sweep — rows the sign-out wipe deliberately RETAINS, so they would
        // outlive the account on a device the flow called cleared.
        await accountWorkQuiesce.quiesceAccountWork()

        // Only now does anything local get removed.
        let receipt = await eraseLocalAccountData()
        // The receipt's completeness has to cross the sign-out boundary: this
        // sheet is torn down a frame later, so the entry surface's banner is the
        // only deletion confirmation the user actually reads.
        lifecycleNoticeStore.record(.deletion(isComplete: receipt.isComplete))
        try? workPermit.commit(ticket) {
            deletionStage = .deleted(receipt)
        }
        // Sign-out ends the session scope and invalidates the work permit, so
        // nothing can post for this account afterwards. The outbox it would
        // have drained was erased above.
        await onSignOut()
    }

    /// Erases every local store this account owns and returns what was removed.
    ///
    /// Without a wired erasure the flow must not claim a cleared device: the
    /// receipt reports every store as unremoved rather than pretending.
    private func eraseLocalAccountData() async -> AccountErasureReceipt {
        guard let accountErasure else {
            return AccountErasureReceipt(erased: [], failed: AccountLocalStore.allCases)
        }
        return await accountErasure.eraseAccountData(accountID: accountContext.accountID)
    }

    // MARK: - Deactivate

    /// Deactivates the account: reversible, and deliberately NOT an erasure.
    ///
    /// The deployed route marks the account `deactivated`, sets an active
    /// subscription to cancel at period end and revokes sessions; signing in
    /// again reactivates it. Because the account comes back, this account's
    /// unsynced writes stay on the device under the ordinary sign-out rule
    /// rather than being purged.
    public func confirmDeactivate() async {
        guard !isDangerousOperationInProgress else { return }
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) {
            isDangerousOperationInProgress = true
            error = nil
        }
        defer {
            try? workPermit.commit(ticket) {
                isDangerousOperationInProgress = false
            }
        }
        do {
            try await repository.deactivateAccount()
            try workPermit.validate(ticket)
        } catch is CancellationError {
            return
        } catch {
            let appError = (error as? AppError) ?? .offline
            try? workPermit.commit(ticket) { self.error = appError }
            return
        }
        lifecycleNoticeStore.record(.deactivated)
        await onSignOut()
    }
}
