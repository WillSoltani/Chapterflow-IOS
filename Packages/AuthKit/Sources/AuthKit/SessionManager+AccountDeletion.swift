import Foundation

// MARK: - Ending a session whose account no longer exists

extension SessionManager {

    /// Ends this session for an account the server has confirmed DELETED.
    ///
    /// ``signOut()`` is reversible on purpose: when the provider's local
    /// sign-out fails it restores `authState` to `.signedIn(previousIdentity)`
    /// so the user is not stranded in a half-signed-out app. A deleted account
    /// has no such state to return to — the account is gone whether or not
    /// Cognito managed to clear its local session — and leaving the app signed
    /// in to it means the session work permit stays active, work keeps being
    /// posted for an account the server deleted, and the signed-out entry
    /// surface that carries the deletion confirmation is never constructed.
    ///
    /// So this is deliberately local and unconditional: the token mirror is
    /// cleared, the generation is advanced (invalidating refresh flights and
    /// step-up waiters), and the state becomes `.signedOut`. It does NOT run
    /// the unsynced-retention wipe that ``signOut()`` performs: that wipe exists
    /// to KEEP a signed-out account's unsynced writes, and this account's work
    /// was erased with the account by the deletion's own purge.
    ///
    /// Call only after a server-confirmed deletion, and only after ``signOut()``
    /// has already had its chance to end the provider session cleanly.
    public func endSessionForDeletedAccount() {
        transitionToSignedOut(clearMirror: true)
    }

    /// Ends the session of an account the server confirmed DEACTIVATED, when the
    /// provider's local sign-out could not (DEACTIVATE, CL-028).
    ///
    /// The same local, unconditional end as ``endSessionForDeletedAccount()``,
    /// for the same reason: handing the session back would let the next request
    /// for it reach a route whose account guard reactivates the account
    /// (`me/devices/unregister/route.ts:13`, `account-guard-policy.ts:15-20`).
    /// Unlike a deletion, the account comes back, so its unsynced writes are
    /// kept: the wiper still runs, against this account's own store only.
    public func endSessionForDeactivatedAccount() {
        if let identity = currentIdentity, let wiper = unsyncedRetentionWiper {
            lastUnsyncedRetentionWarning = (try? wiper(identity.subject)) ?? nil
        }
        transitionToSignedOut(clearMirror: true)
    }

    /// A request for `accountID` was refused with `403 account_deleted`
    /// (REMOTE-DELETE, CL-026). Bound to the account that sent it: a signal for
    /// any account but the current one is stale and changes nothing. What the
    /// end of that session owes (the purge debt, the notice, a teardown that
    /// never resumes) is the installed handler's; this only decides whether the
    /// signal is for this session.
    public func accountDeletedByServer(forAccountID accountID: String) {
        guard currentIdentity?.subject == accountID else { return }
        serverDeletedAccountHandler?(accountID)
    }
}
