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
}
