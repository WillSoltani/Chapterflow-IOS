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
}
