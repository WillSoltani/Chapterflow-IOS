import Foundation

// MARK: - Teardown removal claim (CL-037, invariants 10-11a)

extension APNSRegistrationManager {

    /// Retains this account's claim to delete its device row, for the teardown
    /// that cannot send anything (`SessionPrivateGraph.invalidate()`: session
    /// expiry, Reauth "Sign In Again", a replaced or deleted account).
    ///
    /// Sends no request. If the backend has acknowledged removing this device's
    /// row, no token is stored and nothing is claimed. Otherwise the stored
    /// token — or, when none is stored, a registration that may have reached the
    /// backend without its acknowledgement reaching us — is written as the
    /// account-namespaced removal claim, and the unfinished registration is
    /// dropped (replaying it would re-create the row the claim deletes).
    ///
    /// The claim is drained by this account's next start, before any
    /// registration (`reconcileRegistration`), and cleared only by the
    /// backend's acknowledgement. Another account's manager reads other keys
    /// and so never reads, drains or clears it. Call before ``stopAndReset()``.
    @discardableResult
    public func retainRemovalClaimForTeardown() -> String? {
        let token = storedToken ?? retainedRegistrationClaim?.apnsToken
        guard let token else { return nil }
        retainRemovalClaim(hex: token)
        clearPendingRegistration()
        log.info("APNs removal claim retained at session teardown")
        return token
    }
}
