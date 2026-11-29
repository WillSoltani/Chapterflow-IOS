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
        guard let ticket = try? workPermit.begin() else {
            // The session is already ending, so nothing can be measured. The
            // sheet must not be left on "Checking what is stored on this
            // device…" for good: an unmeasurable device is disclosed as one.
            deletionDisclosure = AccountDeletionDisclosure(
                unsyncedWriteCount: nil,
                downloadedBookCount: nil,
                downloadedBytes: nil
            )
            return
        }
        let accountID = accountContext.accountID
        let unsynced = accountErasure?.unsyncedWriteCount(accountID: accountID)
        var bookCount: Int?
        var bytes: Int64?
        // The measured read (V1-06): an inventory that cannot be read is
        // "we could not check", never "no downloads". The legacy read turned
        // it into an empty list, which this surface then showed as 0.
        if let provider = downloadInfoProvider,
           case .measured(let books) = await provider.readStoredDownloads(userId: accountID) {
            bookCount = books.count
            bytes = books.reduce(Int64(0)) { $0 + $1.totalBytes }
        }
        try? workPermit.commit(ticket) {
            // A deletion still in flight, or waiting on the reader to confirm
            // who they are, keeps its stage: reopening the sheet shows where
            // it stands, never the plain form over a pending request.
            if !isDangerousOperationInProgress { deletionStage = .idle }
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
    ///
    /// ## Why the work permit gates the request and nothing after it
    ///
    /// `SessionWorkPermit` exists so account A's work is never attributed to B
    /// or posted after A signed out, and it is the right gate BEFORE the
    /// request: an inactive permit means this session is ending and no deletion
    /// should be attempted. It is the wrong gate afterwards. Once the deployed
    /// route has answered `{ success: true }` the account is gone, and
    /// `validate` throws `CancellationError` the moment a sign-out quiesces the
    /// permit — a second Sign Out tap, or a forced sign-out from a token
    /// failure, both of which can land while the POST is in flight. Treating
    /// that as "nothing was attempted" returned the sheet to `.idle` over a
    /// DELETED account and left the device holding every store the sign-out
    /// wipe deliberately RETAINS: the outbox, the outcome ledger, the
    /// account-scoped cache including the cached block list, and every note,
    /// highlight and notebook row. Nothing after the confirmation may abandon
    /// the purge; the state written here is this account's own presentation
    /// state, on a model that is torn down with it.
    public func confirmDelete() async {
        guard !isDangerousOperationInProgress else { return }
        guard (try? workPermit.begin()) != nil else {
            // A destructive control that appears to do something must do it.
            // Silently returning here made the button a no-op with no notice,
            // no error and no explanation.
            deletionStage = .blocked(.signedOut)
            error = .unauthenticated
            return
        }
        isDangerousOperationInProgress = true
        deletionStage = .requesting
        error = nil

        do {
            // Server first. This returns only when the deployed route answered
            // `{ success: true }`; every other answer throws.
            try await requestServerDeletion()
        } catch is CancellationError {
            // The request was abandoned before it produced an answer, so
            // whether the server committed the deletion is UNKNOWN — and an
            // unknown is never reported as "nothing happened". Nothing local is
            // touched on this path: only a confirmation authorises that.
            block(.unconfirmed(.offline), error: .offline)
            return
        } catch {
            let appError = (error as? AppError) ?? .offline
            block(.from(appError), error: appError)
            return
        }

        await completeConfirmedDeletion()
    }

    /// Sends the deletion, and when the server answers `reauth_required` (a
    /// sign-in older than its 10-minute window), confirms who the reader is in
    /// the delete sheet and sends it exactly once more, with the same
    /// `{ "confirm": "DELETE" }` body (STEPUP, invariant 13). A cancelled,
    /// failed or expired confirmation replays nothing.
    private func requestServerDeletion() async throws {
        do {
            try await repository.deleteAccount()
        } catch AppError.reauthRequired {
            guard let accountStepUp else { throw AppError.reauthRequired }
            deletionStage = .confirmingIdentity(accountStepUp)
            do {
                try await accountStepUp.confirmIdentity()
            } catch let stepUpError as AppError {
                throw stepUpError
            } catch {
                throw AppError.reauthRequired
            }
            deletionStage = .requesting
            try await repository.deleteAccount()
        }
    }

    /// Everything a server-confirmed deletion owes, in the only order that is
    /// safe, with no gate left that can abandon it.
    private func completeConfirmedDeletion() async {
        // Recorded BEFORE the first local removal. A process death, a store
        // that throws or a download that refuses would otherwise leave a
        // deleted account's rows and gigabytes of audio on the device with
        // nothing left that knows a purge is owed; this is what the next launch
        // reads to finish the job.
        purgeDebtStore.record(AccountPurgeDebt(
            accountID: accountContext.accountID,
            storageNamespace: accountContext.storageNamespace
        ))

        // Stop this account's background writers before anything is removed,
        // and wait for them: a sync drain already in flight would otherwise
        // POST for an account the server has just deleted and write its
        // acknowledgement rows back into the store the purge is about to sweep
        // — rows the sign-out wipe deliberately RETAINS, so they would outlive
        // the account on a device the flow called cleared.
        await accountWorkQuiesce.quiesceAccountWork()

        // Only now does anything local get removed.
        let receipt = await eraseLocalAccountData()
        // Settled only by a receipt that MEASURED every store gone. A partial
        // purge keeps the debt, and the next launch finishes it. The staged
        // captures the erasure keeps by policy are not stores it owns: they
        // are disclosed through the notice below, and never hold the debt
        // open, or every later launch would purge again for rows it will
        // never take (CAPTURE-RESIDUE, CL-029).
        if receipt.ownedStoresErased {
            purgeDebtStore.settle(storageNamespace: accountContext.storageNamespace)
        }
        // The receipt's completeness has to cross the sign-out boundary: this
        // sheet is torn down a frame later, so the entry surface's banner is the
        // only deletion confirmation the user actually reads.
        lifecycleNoticeStore.record(.deletion(isComplete: receipt.isComplete))
        isDangerousOperationInProgress = false
        deletionStage = .deleted(receipt)
        // Ends the session for an account that no longer exists. Unlike an
        // ordinary sign-out this cannot resume the scope: the work permit is
        // invalidated so nothing posts for this account afterwards, and the
        // signed-out entry surface — the one that reads the notice recorded
        // above — is reached whether or not the provider's local sign-out
        // succeeded.
        await onAccountDeleted()
    }

    /// Reports a deletion that did not happen and leaves the session alone.
    private func block(_ reason: AccountDeletionBlock, error appError: AppError) {
        isDangerousOperationInProgress = false
        deletionStage = .blocked(reason)
        self.error = appError
    }

    /// Erases every local store this account owns and returns what was removed.
    ///
    /// Without a wired erasure the flow must not claim a cleared device: the
    /// receipt reports every store as unremoved rather than pretending.
    private func eraseLocalAccountData() async -> AccountErasureReceipt {
        guard let accountErasure else {
            return AccountErasureReceipt(
                erased: [],
                failed: AccountLocalStore.allCases,
                unattributedCaptureResidue: nil
            )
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
    ///
    /// The permit gates the request and nothing after it, for the same reason
    /// ``confirmDelete()`` documents: once the server has confirmed, a sign-out
    /// racing the response must not turn a deactivated account into a session
    /// that was told nothing happened.
    public func confirmDeactivate() async {
        guard !isDangerousOperationInProgress else { return }
        guard (try? workPermit.begin()) != nil else {
            error = .unauthenticated
            return
        }
        isDangerousOperationInProgress = true
        error = nil
        do {
            try await repository.deactivateAccount()
        } catch is CancellationError {
            // Abandoned in flight: whether the account is deactivated is
            // unknown, and the session is left exactly as it was.
            isDangerousOperationInProgress = false
            error = .offline
            return
        } catch {
            isDangerousOperationInProgress = false
            self.error = (error as? AppError) ?? .offline
            return
        }
        lifecycleNoticeStore.record(.deactivated)
        isDangerousOperationInProgress = false
        // The server confirmed: from here nothing is sent for this account and
        // its scope never resumes, whatever the local sign-out returns.
        await onAccountDeactivated()
    }
}
