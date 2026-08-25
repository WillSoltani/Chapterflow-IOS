import Foundation
import Security
import CryptoKit

// MARK: - ExtensionTokenCheck
//
// Reads the shared session from the Keychain without importing the Persistence
// SPM package (extensions do not link the main app's packages). Mirrors the
// Keychain configuration in Persistence/TokenStore.swift and the fingerprint
// domain in Persistence/ExtensionCapture.swift — both must stay in sync, and
// `ExtensionCaptureTests` fails when they drift.
//
// Nothing in this file logs, and nothing returns the account subject to a
// caller: the subject leaves here only as a one-way digest.

// MARK: - Capture attribution (D2-EXTENSION-ATTRIBUTION)

/// The session the extension found, in the terms a capture is stamped with.
struct CaptureSession {
    /// Who this launch's captures belong to.
    let attribution: CaptureAttribution
    /// True when an account was named but its session has already expired.
    /// The capture is still theirs — identity is not authorisation — and the
    /// reader is told the app will need a fresh sign-in to sync it.
    let isSessionExpired: Bool
}

/// Resolves who the active app-group session belongs to, at capture time.
///
/// The three unattributed outcomes are kept apart because they are three
/// different facts: nobody is signed in, a session exists that this process
/// could not read, and a readable session that names no account. None of them
/// is an account, and none is allowed to become one by default — a row that
/// cannot be attributed is held and placed by asking, never assigned to
/// whoever signs in next.
func resolveCaptureSession() -> CaptureSession {
    switch readStoredTokens() {
    case .absent:
        return CaptureSession(attribution: .unattributed(.noStoredSession), isSessionExpired: false)
    case .unreadable:
        return CaptureSession(
            attribution: .unattributed(.sessionUnreadable),
            isSessionExpired: false
        )
    case .readable(let tokens):
        guard let subject = accountSubject(fromIDToken: tokens.idToken) else {
            return CaptureSession(
                attribution: .unattributed(.sessionWithoutSubject),
                isSessionExpired: false
            )
        }
        return CaptureSession(
            attribution: .account(fingerprint: accountFingerprint(of: subject)),
            isSessionExpired: tokens.expiresAt <= Date()
        )
    }
}

/// The stable, one-way name a staged row carries instead of the account id.
///
/// Mirrors `Persistence.AccountFingerprint.of(accountSubject:)`. The App Group
/// outbox is plain `UserDefaults` in a container both extensions and the
/// widgets can read, so the subject itself is never written there; the digest
/// answers the only question the importer asks — is this the account signed in
/// now — without leaving a reversible identifier on disk.
func accountFingerprint(of accountSubject: String) -> String {
    let digest = SHA256.hash(data: Data((accountFingerprintDomain + accountSubject).utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

/// Must equal `Persistence.AccountFingerprint.domain`.
let accountFingerprintDomain = "chapterflow.capture.account.v1:"

// MARK: - Keychain

private struct StoredSessionTokens: Decodable {
    let idToken: String
    let expiresAt: Date
}

/// What the shared Keychain had. `unreadable` is deliberately distinct from
/// `absent`: an item this process cannot decode is not an empty store, and the
/// capture that follows must say so rather than behave as though nobody was
/// signed in.
private enum StoredTokensResult {
    case absent
    case unreadable
    case readable(StoredSessionTokens)
}

private func readStoredTokens() -> StoredTokensResult {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.chapterflow.tokens",
        kSecAttrAccount as String: "auth.tokens",
        kSecAttrAccessGroup as String: "group.com.chapterflow",
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return .absent }
    guard status == errSecSuccess, let data = item as? Data else { return .unreadable }
    guard let tokens = try? JSONDecoder().decode(StoredSessionTokens.self, from: data) else {
        return .unreadable
    }
    return .readable(tokens)
}

// MARK: - JWT

/// Reads the `sub` claim out of an unverified id token.
///
/// The signature is not checked here and cannot be: the trust boundary is the
/// Keychain access group, which only this app's signed targets can open. The
/// claim names the account whose session the main app itself is running on.
private func accountSubject(fromIDToken token: String) -> String? {
    let segments = token.split(separator: ".", omittingEmptySubsequences: false)
    guard segments.count == 3, let payload = base64URLDecode(String(segments[1])) else {
        return nil
    }
    guard let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
          let subject = claims["sub"] as? String,
          !subject.isEmpty
    else {
        return nil
    }
    return subject
}

private func base64URLDecode(_ value: String) -> Data? {
    var encoded = value.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let remainder = encoded.count % 4
    if remainder > 0 { encoded += String(repeating: "=", count: 4 - remainder) }
    return Data(base64Encoded: encoded)
}
