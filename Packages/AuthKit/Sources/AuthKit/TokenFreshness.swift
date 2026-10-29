import Foundation
import Persistence

/// Token freshness judged on Cognito's clock instead of the raw device clock
/// (SKEW, CR2-networking-auth-core-05, W4-SESSION-NETWORK Invariant 17).
///
/// The skew source is server-issued and intrinsic to the token: the JWT `iat`
/// of a token Cognito JUST minted (sign-in, forced refresh) is Cognito's clock
/// at that instant, so `iat - deviceNow` measures how far the device clock is
/// off. Only such a measurement moves the correction; a restored or mirrored
/// token's own claims never do, so untrusted input cannot make an expired
/// token look valid by more than the measured skew. Until something is
/// measured the correction is zero, which is exactly the raw device clock this
/// type replaces.
struct TokenFreshness: Sendable, Equatable {
    /// The largest device-clock error the app corrects for. A larger "skew" is
    /// implausible and measures nothing.
    static let maximumCorrectableSkew: TimeInterval = 24 * 60 * 60
    /// Cognito id tokens live at most 24 h; a longer `exp - iat` is implausible.
    static let maximumTokenLifetime: TimeInterval = 24 * 60 * 60
    /// Cognito's clock minus the device clock, in seconds.
    let serverMinusDevice: TimeInterval

    /// No measurement: the raw device clock.
    init() {
        serverMinusDevice = 0
    }

    /// Measures the skew from a token Cognito minted just before `receivedAt`.
    /// A token without a plausible `iat`/`exp` pair measures nothing.
    init(measuringFreshlyMinted idToken: String, receivedAt: Date) {
        guard let issuedAt = jwtClaimDate("iat", in: idToken),
              let expiresAt = jwtClaimDate("exp", in: idToken),
              expiresAt > issuedAt,
              expiresAt.timeIntervalSince(issuedAt) <= Self.maximumTokenLifetime else {
            serverMinusDevice = 0
            return
        }
        let skew = issuedAt.timeIntervalSince(receivedAt)
        serverMinusDevice = abs(skew) <= Self.maximumCorrectableSkew ? skew : 0
    }

    /// Cognito's clock at the device instant `deviceNow`.
    func serverNow(atDeviceTime deviceNow: Date = Date()) -> Date {
        deviceNow.addingTimeInterval(serverMinusDevice)
    }

    /// Whether the mirrored tokens have expired on Cognito's clock.
    func hasExpired(_ tokens: StoredTokens, atDeviceTime deviceNow: Date = Date()) -> Bool {
        tokens.isExpired(at: serverNow(atDeviceTime: deviceNow))
    }

    /// Whether the mirrored tokens are inside the proactive-refresh window on
    /// Cognito's clock.
    func isNearlyExpired(_ tokens: StoredTokens, atDeviceTime deviceNow: Date = Date()) -> Bool {
        tokens.isNearlyExpired(at: serverNow(atDeviceTime: deviceNow))
    }

    /// Whether an id token's own `exp` has passed on Cognito's clock. A token
    /// whose `exp` cannot be read is not called expired here; verification
    /// rejects it.
    func hasExpired(idToken: String, atDeviceTime deviceNow: Date = Date()) -> Bool {
        guard let expiresAt = jwtClaimDate("exp", in: idToken) else { return false }
        return serverNow(atDeviceTime: deviceNow) >= expiresAt
    }
}

/// Reads a numeric date claim (`iat`, `exp`: seconds since the epoch) from a
/// JWT's payload without verifying it.
func jwtClaimDate(_ claim: String, in token: String) -> Date? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var payload = String(parts[1])
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let remainder = payload.count % 4
    if remainder != 0 {
        payload += String(repeating: "=", count: 4 - remainder)
    }
    guard let data = Data(base64Encoded: payload),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let number = object[claim] as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else {
        return nil
    }
    let seconds = number.doubleValue
    guard seconds.isFinite, seconds > 0 else { return nil }
    return Date(timeIntervalSince1970: seconds)
}
