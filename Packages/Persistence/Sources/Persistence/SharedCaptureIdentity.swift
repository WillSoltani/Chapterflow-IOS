import Foundation

// MARK: - SharedCaptureIdentityStore

/// The token-free signal the Share and Action extensions read to name the
/// account a capture belongs to (D2-EXTENSION-ATTRIBUTION).
///
/// ### Why this exists at all
///
/// An extension is a separate process with its own entitlements. It is
/// deliberately not entitled to the app-private Keychain group the Cognito
/// token triple lives in — D2-AUTH-KEYCHAIN is `NO_EXTENSION_TOKEN_SHARING`,
/// and routing the tokens into the App Group Keychain to make a read work would
/// invert that decision rather than satisfy it. So the extension is told who is
/// signed in through the one surface it legitimately shares with the app: the
/// App Group.
///
/// ### What is published
///
/// The account's ``AccountFingerprint`` and nothing else. The App Group suite is
/// readable by both extensions and the widgets, so the Cognito subject itself
/// never goes in it; a domain-separated digest answers the only question a
/// capture needs answered — which account was signed in when it was made — and
/// leaves no reversible identifier behind. Nothing here is logged.
///
/// ### Lifetime
///
/// Published when a session scope activates, cleared on every path that leaves
/// a signed-out app, and removed by ``AppGroupAccountPurge`` with the rest of
/// the account's App Group content. A fingerprint must not outlive the session
/// that put it there: a stale one would let an extension stamp a capture with an
/// account nobody is signed into, which is the guess D2-EXTENSION-ATTRIBUTION
/// forbids. Absence is the fail-closed state — the capture is staged
/// unattributed, to be placed by asking on import (WP-EXT-02) and never by
/// assignment.
///
/// Absence is not evidence of a signed-out reader, and nothing may report it as
/// one: publishing happens when a scope activates, so the key is also missing on
/// a build that has never been cold-launched since upgrading and after a scope
/// failure clears it under a still-valid session. See
/// ``UnattributedCaptureReason/noPublishedIdentity``.
public struct SharedCaptureIdentityStore: Sendable {

    /// The App Group `UserDefaults` key. `SharedExtensionKit/ExtensionTokenCheck.swift`
    /// spells the same literal — the extension targets cannot link this package —
    /// and `ExtensionCaptureTests` fails when the two drift.
    public static let fingerprintKey = "capture.accountFingerprint"

    /// A published fingerprint is the lowercase hex of a SHA-256: 64 hex digits.
    /// Anything else in the key is a value this build did not write, and it is
    /// not an account.
    static func isWellFormed(_ fingerprint: String) -> Bool {
        fingerprint.count == 64
            && fingerprint.allSatisfy { $0.isNumber || ("a"..."f").contains($0) }
    }

    private let suiteName: String

    /// - Parameter suiteName: override for tests; the App Group suite by default.
    public init(suiteName: String? = nil) {
        self.suiteName = suiteName ?? AppGroup.identifier
    }

    private func suite() -> UserDefaults? { UserDefaults(suiteName: suiteName) }

    // MARK: - Publishing

    /// Names `accountSubject` as the account captures belong to on this device.
    ///
    /// Returns whether a RE-READ found the fingerprint published, not whether
    /// the write returned. An empty subject is not an account: it clears
    /// instead and reports that nothing was published, so a capture made
    /// afterwards is held rather than stamped with nothing.
    @discardableResult
    public func publish(accountSubject: String) -> Bool {
        guard !accountSubject.isEmpty else {
            _ = clear()
            return false
        }
        guard let defaults = suite() else { return false }
        let fingerprint = AccountFingerprint.of(accountSubject: accountSubject)
        defaults.set(fingerprint, forKey: Self.fingerprintKey)
        return defaults.string(forKey: Self.fingerprintKey) == fingerprint
    }

    /// Removes the published fingerprint and returns whether a RE-READ found it
    /// gone. A suite this process cannot open is unanswerable, which is never a
    /// cleared one.
    @discardableResult
    public func clear() -> Bool {
        guard let defaults = suite() else { return false }
        defaults.removeObject(forKey: Self.fingerprintKey)
        return defaults.object(forKey: Self.fingerprintKey) == nil
    }

    /// The fingerprint currently published, or `nil` when nothing well-formed is.
    public func publishedFingerprint() -> String? {
        guard let value = suite()?.string(forKey: Self.fingerprintKey),
              Self.isWellFormed(value) else { return nil }
        return value
    }
}
