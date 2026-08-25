import Foundation

// MARK: - Capture attribution (D2-EXTENSION-ATTRIBUTION)
//
// Resolves who a capture belongs to, from the one surface an extension process
// legitimately shares with the app: the App Group.
//
// Nothing here reads the Keychain, and that is the point. D2-AUTH-KEYCHAIN is
// NO_EXTENSION_TOKEN_SHARING: the Cognito token triple lives in the app-private
// application-identifier Keychain group, and ShareExtension / ActionExtension
// are entitled only to `group.com.chapterflow`. The two are deliberately
// disjoint, so a Keychain lookup from here could only ever fail — an earlier
// build searched the App Group Keychain for a token nothing writes there and
// got `.unattributed` for every reader, signed in or not. Routing the tokens
// into the shared Keychain to make that lookup work would invert the decision
// rather than satisfy it.
//
// So the main app publishes a fingerprint instead: a one-way digest of the
// signed-in account's subject, written into the App Group by
// `Persistence.SharedCaptureIdentityStore` when a session activates and cleared
// on every path that leaves the app signed out. This file only reads it. No
// subject and no token is in this process, and nothing here logs.
//
// The file name is historical; the Xcode target membership is keyed to it.

/// The App Group container identifier shared with the main app.
private let captureAppGroupIdentifier = "group.com.chapterflow"

/// UserDefaults key — must match `Persistence.SharedCaptureIdentityStore.fingerprintKey`.
/// `ExtensionCaptureTests` reads both trees and fails when they drift.
private let captureFingerprintKey = "capture.accountFingerprint"

/// The session the extension found, in the terms a capture is stamped with.
struct CaptureSession {
    /// Who this launch's captures belong to.
    let attribution: CaptureAttribution
}

/// Resolves who the active app-group session belongs to, at capture time.
///
/// The three unattributed outcomes are kept apart because they are three
/// different READS: no fingerprint published, a shared container this process
/// could not open, and a published value that names no account this build
/// recognises. None of them is a statement about who is signed in — this
/// process cannot see that — and none may be reported to the reader as one.
/// None of them is an account, and none is allowed to become one by default — a
/// row that cannot be attributed is held and placed by asking, never assigned to
/// whoever signs in next.
func resolveCaptureSession() -> CaptureSession {
    guard let defaults = UserDefaults(suiteName: captureAppGroupIdentifier) else {
        // Unanswerable is not empty: this process cannot see the App Group at
        // all, which is a different thing from finding nothing published in it.
        return CaptureSession(attribution: .unattributed(.sessionUnreadable))
    }
    guard let published = defaults.object(forKey: captureFingerprintKey) else {
        // Nothing published. That is all this process knows: it cannot see
        // sign-in state, and the key is also absent for a reader who IS signed
        // in — on a build that publishes but has not been cold-launched yet, or
        // after a scope failure cleared it under a still-valid session. So the
        // reason is named for the read, and the screen says what was observed
        // rather than declaring the reader signed out.
        return CaptureSession(attribution: .unattributed(.noPublishedIdentity))
    }
    guard let fingerprint = published as? String else {
        return CaptureSession(attribution: .unattributed(.sessionUnreadable))
    }
    guard isCaptureFingerprint(fingerprint) else {
        // Something is published, and it is not a name this build can stamp a
        // row with. Say that, rather than stamping the row with it.
        return CaptureSession(attribution: .unattributed(.sessionWithoutSubject))
    }
    return CaptureSession(attribution: .account(fingerprint: fingerprint))
}

/// A published fingerprint is the lowercase hex of a SHA-256: 64 hex digits.
///
/// Mirrors `Persistence.SharedCaptureIdentityStore.isWellFormed(_:)`. The digest
/// is computed by the main app; this process never sees the subject it was made
/// from and never computes one, so no hashing domain is duplicated here.
private func isCaptureFingerprint(_ value: String) -> Bool {
    value.count == 64 && value.allSatisfy { $0.isNumber || ("a"..."f").contains($0) }
}
