@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation

/// The session operation a failure came from.
///
/// It matters for exactly one Amplify shape: `.notAuthorized` means "wrong
/// email or password" on sign-in, but "the refresh token was revoked" on
/// refresh and restore (W4-SESSION-NETWORK Invariant 1).
enum SessionOperationPath: Sendable, Equatable {
    case signIn
    case refresh
    case restore
}

/// The three classes every restore, refresh and sign-in failure falls into
/// (W4-SESSION-NETWORK Invariant 1). Classify an error only AFTER
/// ``mapSessionError(_:path:)``, which reads the typed underlying Amplify
/// error, never its `localizedDescription`.
///
/// Cancellation is not a failure and is never classified: callers test
/// `isCancellation` first.
enum SessionFailureClass: Sendable, Equatable {
    /// The provider ended this session: Amplify `.sessionExpired` (a revoked or
    /// expired refresh token), `.signedOut`, a verified identity or subject
    /// mismatch, or `.notAuthorized` on refresh or restore. On the restore and
    /// refresh paths ONLY this class may sign out, delete the token mirror or
    /// call Amplify `signOut` (Invariant 2).
    case genuineAuth
    /// The provider could not be reached or asked us to wait: Amplify's
    /// `AWSCognitoAuthError.network`, a `URLError` transport code, Cognito
    /// throttling, an app deadline expiring — and any failure that is neither
    /// genuine nor local, because only a proven end of session may destroy the
    /// refresh token. Never signs out.
    case transient
    /// The local token mirror is corrupt or unreadable (`LocalAuthDegraded`).
    case localDegrade

    init(classifying error: Error) {
        if error is LocalAuthDegraded {
            self = .localDegrade
        } else if let appError = error as? AppError, appError.isAuthenticationFailure {
            self = .genuineAuth
        } else {
            self = .transient
        }
    }
}

/// Typed recognisers for Amplify's network and throttling shapes.
enum AmplifyFailureShape {
    /// `URLError` codes that mean "the network did not carry the request".
    static let transportCodes: Set<URLError.Code> = [
        .notConnectedToInternet,
        .networkConnectionLost,
        .timedOut,
        .cannotFindHost,
        .cannotConnectToHost,
        .dnsLookupFailed,
        .internationalRoamingOff,
        .dataNotAllowed,
        .callIsActive,
        .cannotLoadFromNetwork,
        .secureConnectionFailed,
        .backgroundSessionWasDisconnected,
    ]

    static func isTransport(_ error: URLError) -> Bool {
        transportCodes.contains(error.code)
    }

    /// `true` when Amplify reports that the network failed: a `.service` or
    /// `.unknown` error whose typed underlying error (followed through nested
    /// Amplify errors) is `AWSCognitoAuthError.network` — the shape of
    /// `makeOfflineSignedInSession` and of the CRT connectivity mapping
    /// (`CommonRunTimeError+AuthErrorConvertible.swift:36`) — or a transport
    /// `URLError`.
    static func isNetworkUnavailable(_ error: AuthError) -> Bool {
        switch error {
        case .service(_, _, let underlying?), .unknown(_, let underlying?):
            return isNetworkCause(underlying, depth: 0)
        default:
            return false
        }
    }

    /// `true` for Cognito throttling: `LimitExceededException` and
    /// `TooManyRequestsException` reach AuthKit as `.service(…,
    /// AWSCognitoAuthError.limitExceeded / .requestLimitExceeded)`
    /// (`AWSCongnitoIdentityProvider+AuthErrorConvertible.swift:63-64`, `:111`).
    static func isThrottled(_ error: AuthError) -> Bool {
        guard case .service(_, _, let underlying?) = error,
              let cognitoError = underlying as? AWSCognitoAuthError else {
            return false
        }
        switch cognitoError {
        case .limitExceeded, .requestLimitExceeded:
            return true
        default:
            return false
        }
    }

    private static func isNetworkCause(_ error: Error, depth: Int) -> Bool {
        if let cognitoError = error as? AWSCognitoAuthError, case .network = cognitoError {
            return true
        }
        if let urlError = error as? URLError {
            return isTransport(urlError)
        }
        if depth < 4, let amplifyError = error as? AmplifyError, let underlying = amplifyError.underlyingError {
            return isNetworkCause(underlying, depth: depth + 1)
        }
        return false
    }
}

/// Maps a failure from `AuthService`'s session operations into the app's
/// error space, path-aware (Invariant 1).
///
/// - Cancellation (including `URLError.cancelled`) stays `CancellationError`.
/// - A transport `URLError` and Amplify's network shape are `.offline` on every
///   path.
/// - On refresh and restore, `.notAuthorized` is a genuine `.unauthenticated`
///   and Cognito throttling is `.offline`; any other unrecognised non-Amplify
///   error is a transient `auth_service` server error, never `.unauthenticated`
///   (only a proven end of session may sign out).
/// - Sign-in keeps today's mapping (W5-SIGNIN-ACCOUNT owns its copy and the
///   string-matching branches of ``mapAmplifyError(_:)``).
func mapSessionError(_ error: Error, path: SessionOperationPath) -> Error {
    if let appError = error as? AppError { return appError }
    if let providerError = error as? AuthProviderError { return providerError }
    if error.isCancellation { return CancellationError() }
    if let urlError = error as? URLError, AmplifyFailureShape.isTransport(urlError) {
        return AppError.offline
    }
    if let authError = error as? AuthError {
        if path != .signIn {
            if case .notAuthorized = authError { return AppError.unauthenticated }
            if AmplifyFailureShape.isThrottled(authError) { return AppError.offline }
        }
        return mapAmplifyError(authError)
    }
    guard path == .signIn else {
        return AppError.server(
            code: "auth_service",
            message: "We couldn't complete sign-in. Please try again.",
            requestId: nil
        )
    }
    return AppError.unauthenticated
}
