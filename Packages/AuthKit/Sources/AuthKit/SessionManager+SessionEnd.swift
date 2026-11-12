import CoreKit
import Foundation
import Persistence

// How a session end tells the truth: the token mirror's deletion is confirmed by
// re-read (MIRROR, CL-062), and an unrecoverable end leaves the reader a notice
// (EXPIRY, CL-091).
extension SessionManager {
    // MARK: - Token mirror deletion

    /// Deletes the token mirror, then re-reads it. `true` only when the read
    /// found nothing: a thrown delete, a delete that left the item readable,
    /// and a Keychain that cannot answer all leave the item unconfirmed.
    func deleteMirrorConfirmed() -> Bool {
        try? tokenStore.delete()
        return tokenStore.inspectHealth() == .healthy(hasSession: false)
    }

    /// For the session ends that cannot refuse: a surviving item becomes a
    /// durable debt, settled before the next restoration.
    func clearMirrorOrRecordDebt() {
        if deleteMirrorConfirmed() {
            sessionRecords.mirrorDebt.settle()
        } else {
            sessionRecords.mirrorDebt.record()
        }
    }

    /// Retries an owed delete. `false` while the item is still not confirmed
    /// gone, when a restoration must not run: it would read the item as
    /// evidence of the session that ended.
    func settleMirrorDebt() -> Bool {
        guard sessionRecords.mirrorDebt.isOwed else { return true }
        guard deleteMirrorConfirmed() else { return false }
        sessionRecords.mirrorDebt.settle()
        return true
    }

    // MARK: - Session expiry notice

    /// Records the session-expired notice for a genuine end of session. A
    /// transient or local failure is not an expiry, whatever ended the session.
    func recordSessionExpiry(after error: Error) {
        guard SessionFailureClass(classifying: error) == .genuineAuth else { return }
        sessionRecords.notices.recordSessionExpiredUnlessPending()
    }

    /// `true` when the mirror proves a session existed before this launch. A
    /// cold launch with an empty mirror had nothing to expire.
    var mirrorProvesPriorSession: Bool {
        tokenStore.inspectHealth() == .healthy(hasSession: true)
    }

    // MARK: - Unsynced-retention warning (WIPER, CL-025)

    /// The last sign-out's retention warning, handed over once, and only when
    /// it measured a nonzero count: a zero is never shown.
    public func takeUnsyncedRetentionWarning() -> UnsyncedRetentionWarning? {
        defer { lastUnsyncedRetentionWarning = nil }
        guard let warning = lastUnsyncedRetentionWarning, warning.retainedWriteCount > 0 else { return nil }
        return warning
    }

    // MARK: - Degraded mirror recovery (DEGRADE, CL-031)

    /// The degraded state's one action, "Sign in again"
    /// (D2-CORRUPTION-POLICY = READ_ONLY_DEGRADE_CONSENTED_RESET): the reader's
    /// tap is the consent.
    ///
    /// Amplify's session is cleared FIRST, while the blocking surface is still
    /// up, because Amplify refuses a sign-in while a session is active and the
    /// entry surface appears the moment this ends. Then the consented reset
    /// clears the corrupt item, and a re-read confirms it: an item that
    /// survives is a recorded debt, settled before the next restoration, so it
    /// is never read back as a session. Ends signed out either way.
    @discardableResult
    public func resetDegradedLocalAuth() async -> Bool {
        guard localAuthDegrade != nil, currentIdentity != nil, !isSigningOut else { return false }
        if let hermeticSignOut {
            _ = await hermeticSignOut()
        } else if let authService {
            _ = await authService.signOut()
        }
        let cleared = (try? resetLocalAuthState(consent: LocalResetConsent(granted: true))) ?? false
        guard cleared, tokenStore.inspectHealth() == .healthy(hasSession: false) else {
            sessionRecords.mirrorDebt.record()
            localAuthDegrade = nil
            transitionToSignedOut(clearMirror: false)
            return false
        }
        sessionRecords.mirrorDebt.settle()
        return true
    }
}
