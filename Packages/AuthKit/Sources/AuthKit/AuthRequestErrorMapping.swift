@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation

// ERRMAP (CR2-networking-auth-core-02): the path-aware mapping every
// `AuthService` call throws through. The session paths' classification
// (`mapSessionError(_:path:)`, `SessionFailureClass`, `AmplifyFailureShape`)
// is W4-SESSION-NETWORK's, in `AuthFailureClassification.swift`, and stays as
// it is: this file adds the account requests that file has no path for, and
// the one refresh/restore refinement the typed mapping needs, on top of it.

/// The `AuthService` call a failure came from.
///
/// `.notAuthorized` means "wrong email or password" on sign-in, "the refresh
/// token was revoked" on refresh and restore, and neither of those on a
/// sign-up or password-reset request.
enum AuthRequestPath: Sendable, Equatable {
    case signIn
    case refresh
    case restore
    /// Confirming a sign-up code. No password is involved, and Cognito answers
    /// `NotAuthorizedException` for a user who is not awaiting confirmation.
    case confirmSignUp
    /// Sign-up, resending a code, and both steps of a password reset.
    case accountRequest
}

extension AppError {
    /// The server code of the one failure both unconfirmed shapes become: Amplify's
    /// returned `.confirmSignUp` step and the thrown `.userNotConfirmed` error.
    private static let userNotConfirmedCode = "user_not_confirmed"

    /// The account exists but its email was never confirmed. The log-in path
    /// acts on the code, never on the message.
    static var userNotConfirmed: AppError {
        .server(
            code: userNotConfirmedCode,
            message: String(localized: "Please verify your email before signing in."),
            requestId: nil
        )
    }

    var isUserNotConfirmed: Bool { code == Self.userNotConfirmedCode }

    private static let emailAlreadyRegisteredCode = "email_already_registered"

    /// The code was right, but a confirmed account already owns the email. The
    /// code screen acts on the code, never on the message.
    static var emailAlreadyRegistered: AppError {
        .server(
            code: emailAlreadyRegisteredCode,
            message: String(localized: "An account with this email already exists."),
            requestId: nil
        )
    }

    var isEmailAlreadyRegistered: Bool { code == Self.emailAlreadyRegisteredCode }

    /// The generic sentence: a Cognito failure nothing here recognises.
    static var authServiceFailure: AppError {
        .server(
            code: "auth_service",
            message: String(localized: "We couldn't complete sign-in. Please try again."),
            requestId: nil
        )
    }
}

extension AmplifyFailureShape {
    /// The typed Cognito failure inside a `.service` error, followed through
    /// nested Amplify errors.
    static func cognitoCause(of error: AuthError) -> AWSCognitoAuthError? {
        guard case .service(_, _, let underlying?) = error else { return nil }
        return cognitoCause(underlying, depth: 0)
    }

    private static func cognitoCause(_ error: Error, depth: Int) -> AWSCognitoAuthError? {
        if let cognitoError = error as? AWSCognitoAuthError { return cognitoError }
        if depth < 4, let amplifyError = error as? AmplifyError, let underlying = amplifyError.underlyingError {
            return cognitoCause(underlying, depth: depth + 1)
        }
        return nil
    }
}

/// Maps a failure from an `AuthService` call into the app's error space,
/// path-aware (ERRMAP invariants 1 and 2).
///
/// - The session paths keep W4-SESSION-NETWORK's ``mapSessionError(_:path:)``
///   (cancellation, transport, `.notAuthorized` and throttling, the non-Amplify
///   fallback), with one refinement: on refresh and restore any other
///   `.service` failure is the transient `auth_service` error. The typed
///   sign-in copy describes a form those paths do not have, and only a proven
///   end of session may sign out.
/// - `.notAuthorized` says "wrong email or password" on sign-in only. Confirming
///   a code involves no password, and Cognito answers `NotAuthorizedException`
///   there for a user who is not awaiting confirmation; on the other account
///   requests it is a refusal this client cannot name.
/// - Every other Amplify failure goes through ``mapAmplifyError(_:)``, the one
///   mapping every path shares.
/// - An unrecognised non-Amplify error on an account request is the same
///   `auth_service` failure: there is no session for it to end.
func mapAuthRequestError(_ error: Error, path: AuthRequestPath) -> Error {
    switch path {
    case .signIn:
        return mapSessionError(error, path: .signIn)
    case .refresh, .restore:
        let sessionPath: SessionOperationPath = path == .refresh ? .refresh : .restore
        if !error.isCancellation, let authError = error as? AuthError, case .service = authError,
           !AmplifyFailureShape.isThrottled(authError), !AmplifyFailureShape.isNetworkUnavailable(authError) {
            return AppError.authServiceFailure
        }
        return mapSessionError(error, path: sessionPath)
    case .confirmSignUp, .accountRequest:
        if !error.isCancellation, let authError = error as? AuthError, case .notAuthorized = authError {
            return path == .confirmSignUp
                ? AppError.invalidInput(String(
                    localized: "This code can't be used. Your email may already be verified. Try logging in."
                ))
                : AppError.authServiceFailure
        }
        if path == .confirmSignUp, let authError = error as? AuthError,
           AmplifyFailureShape.cognitoCause(of: authError) == .aliasExists {
            return AppError.emailAlreadyRegistered
        }
        // Sign-in's mapping, which shares every other Amplify case with these
        // requests. Its one sign-in-only answer is the fallback for an error
        // nothing names: sign-in ends signed out, an account request has no
        // session to end.
        let mapped = mapSessionError(error, path: .signIn)
        if !(error is AppError), !(error is AuthError), case .unauthenticated? = mapped as? AppError {
            return AppError.authServiceFailure
        }
        return mapped
    }
}
