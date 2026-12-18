import Foundation

// MARK: - Local auth-state corruption policy (D2-CORRUPTION-POLICY)
//
// READ_ONLY_DEGRADE_CONSENTED_RESET: when local auth state (the persisted token
// mirror) is corrupt or unreadable, the app degrades to a read-only state with a
// typed reason. It NEVER deletes or resets the stored item automatically — a
// destructive reset requires an explicit, caller-supplied consent value.

/// Why local auth state degraded to read-only instead of resetting.
public enum LocalAuthDegradeReason: Sendable, Equatable {
    /// A token item exists but its bytes could not be decoded as ``StoredTokens``.
    case corruptTokenData
    /// The Keychain item could not be read (e.g. `errSecMissingEntitlement`,
    /// locked device). The item is left untouched; the session stays read-only.
    case unreadableKeychain
}

/// The health of the local (on-device) auth mirror.
public enum LocalAuthStateHealth: Sendable, Equatable {
    /// The mirror is readable. `hasSession` is `true` when a decodable token
    /// item is present, `false` when the store is simply empty.
    case healthy(hasSession: Bool)
    /// The mirror is corrupt or unreadable and must be treated as read-only.
    /// The stored bytes are retained; no automatic reset occurs.
    case degradedReadOnly(LocalAuthDegradeReason)

    /// `true` when the caller must NOT trust the mirror for writes and must
    /// obtain explicit consent before any destructive recovery.
    public var isDegraded: Bool {
        if case .degradedReadOnly = self { return true }
        return false
    }
}

/// Explicit consent required before a destructive local reset.
///
/// A reset is never automatic: the caller must construct this value in response
/// to a user action and pass it to ``TokenStore/resetWithConsent(_:)``. The
/// initializer is intentionally explicit so a reset cannot be triggered by a
/// default-constructed or accidentally-forwarded value.
public struct LocalResetConsent: Sendable, Equatable {
    /// Whether the user explicitly authorized destroying local auth state.
    public let isGranted: Bool

    public init(granted: Bool) {
        self.isGranted = granted
    }
}
