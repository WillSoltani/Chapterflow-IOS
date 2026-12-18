import Foundation
import Security

// MARK: - StoredTokens

/// Tokens persisted to the Keychain after a successful Cognito auth operation.
public struct StoredTokens: Sendable, Codable, Equatable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let idToken: String
    public let accessToken: String
    public let refreshToken: String
    /// Absolute expiry derived from the JWT `exp` claim.
    public let expiresAt: Date

    public init(
        idToken: String,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date
    ) {
        self.idToken = idToken
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    public func isExpired(at date: Date = Date()) -> Bool {
        date >= expiresAt
    }

    /// Returns `true` when within 5 minutes of expiry — triggers a proactive refresh.
    public func isNearlyExpired(at date: Date = Date()) -> Bool {
        date.addingTimeInterval(300) >= expiresAt
    }

    /// Token values are secrets and must never enter logs or debugger reflection.
    public var description: String { "StoredTokens(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["contents": "redacted"])
    }
}

// MARK: - TokenStoring

/// Abstraction over token persistence, enabling in-memory fakes in tests.
public protocol TokenStoring: Sendable {
    func save(_ tokens: StoredTokens) throws
    func load() throws -> StoredTokens?
    func delete() throws

    /// Non-destructively reports the health of the persisted mirror
    /// (D2-CORRUPTION-POLICY). Corrupt or unreadable state degrades read-only
    /// with a typed reason; the stored bytes are never mutated.
    func inspectHealth() -> LocalAuthStateHealth

    /// The only destructive clear on a corruption. Requires explicit consent;
    /// a non-granted consent is a no-op that returns `false`.
    @discardableResult
    func resetWithConsent(_ consent: LocalResetConsent) throws -> Bool
}

extension TokenStoring {
    /// Default health probe derived from ``load()``: a decodable item is
    /// `healthy`, a ``PersistenceError/invalidTokenData`` failure is
    /// `corruptTokenData`, and any other read failure is `unreadableKeychain`.
    /// Concrete stores (e.g. ``TokenStore``) may override with a probe that
    /// avoids decoding the whole item.
    public func inspectHealth() -> LocalAuthStateHealth {
        do {
            return .healthy(hasSession: try load() != nil)
        } catch PersistenceError.invalidTokenData {
            return .degradedReadOnly(.corruptTokenData)
        } catch {
            return .degradedReadOnly(.unreadableKeychain)
        }
    }

    @discardableResult
    public func resetWithConsent(_ consent: LocalResetConsent) throws -> Bool {
        guard consent.isGranted else { return false }
        try delete()
        return true
    }
}

// MARK: - TokenStore

/// Keychain-backed token store that persists the Cognito token triple.
///
/// ## Token Ownership
/// `TokenStore` is a **read-mostly mirror** of the Amplify session. In production,
/// the AuthKit `SessionManager` lifecycle authority is the only component that writes
/// to this store, after it has verified sign-in, restoration, or refresh through the
/// active Amplify/Cognito session. No other production path may call `save(_:)`.
///
/// Extensions never read, write or delete these tokens: there is no extension
/// token sharing (D2-AUTH-KEYCHAIN = NO_EXTENSION_TOKEN_SHARING), and the Share
/// and Action extensions declare no `keychain-access-groups` at all. Capture
/// attribution comes from ``SharedCaptureIdentityStore``, the account
/// fingerprint the app publishes into the App Group.
///
/// ## Keychain Security
/// Items use `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`:
/// - Available after first device unlock (required for BGTask background refresh).
/// - Never synced to iCloud Keychain or migrated to new devices.
/// - Items live in the app-private (application-identifier) access group — never
///   the App Group Keychain — so extensions cannot read them
///   (D2-AUTH-KEYCHAIN = NO_EXTENSION_TOKEN_SHARING). See ``KeychainConfiguration``.
///
/// ## Corruption policy (D2-CORRUPTION-POLICY = READ_ONLY_DEGRADE_CONSENTED_RESET)
/// ``load()`` throws ``PersistenceError/invalidTokenData`` on undecodable bytes but
/// never deletes them. ``inspectHealth()`` reports a typed read-only degrade reason
/// without mutating the store, and ``resetWithConsent(_:)`` performs the only
/// destructive clear — and only when the caller passes explicit consent.
///
/// Thread-safety: `save/load/delete` are individually thread-safe (Security framework
/// serialises its operations). All call sites are `@MainActor`, so no additional
/// synchronisation is needed.
public struct TokenStore: TokenStoring, Sendable {
    /// The Keychain configuration — exposed so callers can verify security
    /// attributes (accessibility, access group) without real Keychain access in tests.
    public let configuration: KeychainConfiguration
    private let account: String

    // The backing Keychain store. Production uses SystemKeychain so all queries
    // carry the app-private access group + correct accessibility attribute. Tests
    // may inject an InMemoryKeychain to exercise corrupt-byte handling
    // deterministically without the real SecItem API.
    private let keychain: any KeychainStoring

    public init(
        configuration: KeychainConfiguration = .default,
        account: String = "auth.tokens"
    ) {
        self.configuration = configuration
        self.account = account
        self.keychain = SystemKeychain(configuration: configuration)
    }

    /// Test-only initializer that injects a ``KeychainStoring`` backend so
    /// corruption and access-failure paths can be exercised without real Keychain.
    init(
        configuration: KeychainConfiguration,
        account: String,
        keychain: any KeychainStoring
    ) {
        self.configuration = configuration
        self.account = account
        self.keychain = keychain
    }

    public func save(_ tokens: StoredTokens) throws {
        let data = try JSONEncoder().encode(tokens)
        try keychain.set(data, for: account)
    }

    public func load() throws -> StoredTokens? {
        guard let data = try keychain.data(for: account) else { return nil }
        do {
            return try JSONDecoder().decode(StoredTokens.self, from: data)
        } catch {
            throw PersistenceError.invalidTokenData
        }
    }

    public func delete() throws {
        try keychain.remove(account)
    }

    // MARK: - Corruption policy (READ_ONLY_DEGRADE_CONSENTED_RESET)

    /// Non-destructively probes the stored auth mirror.
    ///
    /// Never deletes or rewrites the item. A corrupt or unreadable item degrades to
    /// ``LocalAuthStateHealth/degradedReadOnly(_:)`` with a typed reason so callers
    /// can enter a read-only session instead of silently resetting.
    public func inspectHealth() -> LocalAuthStateHealth {
        let data: Data?
        do {
            data = try keychain.data(for: account)
        } catch {
            return .degradedReadOnly(.unreadableKeychain)
        }
        guard let data else { return .healthy(hasSession: false) }
        if (try? JSONDecoder().decode(StoredTokens.self, from: data)) != nil {
            return .healthy(hasSession: true)
        }
        return .degradedReadOnly(.corruptTokenData)
    }

    /// Destructively clears local auth state — the only path that deletes on a
    /// corruption. Requires explicit consent; a non-granted consent is a no-op.
    ///
    /// - Returns: `true` when the item was cleared, `false` when consent was withheld.
    @discardableResult
    public func resetWithConsent(_ consent: LocalResetConsent) throws -> Bool {
        guard consent.isGranted else { return false }
        try delete()
        return true
    }
}

#if DEBUG
// MARK: - InMemoryTokenStore

/// A non-persistent, thread-safe token store for use in tests and Previews.
///
/// The real `TokenStore` calls `SecItem*` APIs that require a keychain-access-group
/// entitlement unavailable in bare test bundles. Use this instead.
public final class InMemoryTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _tokens: StoredTokens?

    public init(tokens: StoredTokens? = nil) {
        self._tokens = tokens
    }

    public func save(_ tokens: StoredTokens) throws {
        lock.withLock { _tokens = tokens }
    }

    public func load() throws -> StoredTokens? {
        lock.withLock { _tokens }
    }

    public func delete() throws {
        lock.withLock { _tokens = nil }
    }
}
#endif
