@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation
import Testing
@testable import AuthKit

/// NETMAP (CR2-networking-auth-core-03), red-team A: typed classification of
/// Amplify failures.
///
/// Every Amplify shape here is constructed exactly as amplify-swift 2.58.4
/// builds it (`AWSCognitoAuthPlugin`): the offline tokens failure from
/// `AuthCognitoSignedInSessionHelper.makeOfflineSignedInSession()` (`:25-29`),
/// the CRT connectivity mapping (`CommonRunTimeError+AuthErrorConvertible.swift:36`),
/// and the expired session from `makeExpiredSignedInSession` (`:53-57`). The
/// classifier reads the TYPED underlying error; nothing here may depend on
/// `localizedDescription` text (W5-SIGNIN-ACCOUNT owns those string branches).
@Suite("Amplify failure classification")
struct AmplifyFailureClassificationTests {
    struct Shape: Sendable, CustomTestStringConvertible {
        let name: String
        let error: AuthError
        let expectedCode: String
        var testDescription: String { name }
    }

    static let shapes: [Shape] = [
        Shape(
            name: "service(…, AWSCognitoAuthError.network) → offline",
            error: amplifyOfflineTokensError(),
            expectedCode: "offline"
        ),
        Shape(
            name: "CRT connectivity service(name, message, .network) → offline",
            error: .service("AWS_IO_SOCKET_NETWORK_DOWN", "network down", AWSCognitoAuthError.network),
            expectedCode: "offline"
        ),
        Shape(
            name: "service(…, URLError(.notConnectedToInternet)) → offline",
            error: .service("transport", "retry", URLError(.notConnectedToInternet)),
            expectedCode: "offline"
        ),
        Shape(
            name: "service wrapping service(…, AWSCognitoAuthError.network) → offline (nested cause)",
            error: .service("outer", "retry", AuthError.service("inner", "retry", AWSCognitoAuthError.network)),
            expectedCode: "offline"
        ),
        Shape(
            name: "sessionExpired → reauthRequired",
            error: amplifySessionExpiredError(),
            expectedCode: "reauth_required"
        ),
        Shape(
            name: "signedOut → unauthenticated",
            error: .signedOut("There is no user signed in", "Sign in", nil),
            expectedCode: "unauthenticated"
        ),
    ]

    @Test("mapAmplifyError classifies by the typed underlying error", arguments: shapes)
    func mapsTypedShapes(_ shape: Shape) {
        #expect(mapAmplifyError(shape.error).code == shape.expectedCode)
    }

    @Test("notAuthorized keeps the sign-in copy on the sign-in mapper")
    func notAuthorizedKeepsSignInCopy() {
        let mapped = mapAmplifyError(.notAuthorized("Incorrect username or password.", "Check", nil))
        #expect(mapped.errorDescription == "The email or password is incorrect.")
    }

    // MARK: Session paths (restore, refresh, sign-in)

    @Test(
        "a URLError transport failure is offline on every path",
        arguments: [SessionOperationPath.signIn, .refresh, .restore]
    )
    func transportFailureIsOffline(_ path: SessionOperationPath) {
        let mapped = mapSessionError(URLError(.notConnectedToInternet), path: path)
        #expect((mapped as? AppError)?.code == "offline")
        #expect(SessionFailureClass(classifying: mapped) == .transient)
    }

    @Test(
        "notAuthorized is genuine on refresh and restore only",
        arguments: [
            (SessionOperationPath.signIn, "invalid_input"),
            (.refresh, "unauthenticated"),
            (.restore, "unauthenticated"),
        ]
    )
    func notAuthorizedIsGenuineOnSessionPathsOnly(_ path: SessionOperationPath, _ expectedCode: String) {
        let mapped = mapSessionError(
            AuthError.notAuthorized("Refresh Token has been revoked", "Sign in", nil),
            path: path
        )
        #expect((mapped as? AppError)?.code == expectedCode)
        if path != .signIn {
            #expect(SessionFailureClass(classifying: mapped) == .genuineAuth)
        }
    }

    /// `LimitExceededException` and `TooManyRequestsException` reach AuthKit as
    /// these two typed cases (`AWSCongnitoIdentityProvider+AuthErrorConvertible.swift:63-64`, `:111`).
    @Test("Cognito throttling on refresh and restore is transient and reads offline")
    func throttlingIsTransient() {
        for throttle in [AWSCognitoAuthError.limitExceeded, .requestLimitExceeded] {
            for path in [SessionOperationPath.refresh, .restore] {
                let mapped = mapSessionError(AuthError.service("Rate exceeded", "Retry", throttle), path: path)
                #expect((mapped as? AppError)?.code == "offline")
                #expect(SessionFailureClass(classifying: mapped) == .transient)
            }
        }
    }

    @Test("the Amplify offline shape is transient on every path")
    func amplifyOfflineShapeIsTransient() {
        for path in [SessionOperationPath.signIn, .refresh, .restore] {
            let mapped = mapSessionError(amplifyOfflineTokensError(), path: path)
            #expect((mapped as? AppError)?.code == "offline")
            #expect(SessionFailureClass(classifying: mapped) == .transient)
        }
    }

    @Test("expired and signed-out sessions are genuine on refresh and restore")
    func expiredAndSignedOutAreGenuine() {
        for path in [SessionOperationPath.refresh, .restore] {
            let expired = mapSessionError(amplifySessionExpiredError(), path: path)
            #expect(SessionFailureClass(classifying: expired) == .genuineAuth)
            #expect(SessionFailureClass(classifying: mapSessionError(
                AuthError.signedOut("No user", "Sign in", nil), path: path
            )) == .genuineAuth)
        }
    }

    @Test("a cancelled URL load stays cancellation, never a sign-in failure")
    func cancelledLoadIsCancellation() {
        #expect(mapSessionError(URLError(.cancelled), path: .refresh) is CancellationError)
        #expect(mapSessionError(CancellationError(), path: .restore) is CancellationError)
    }

    @Test("an unclassified non-Amplify error on refresh or restore is transient, never a sign-out")
    func unclassifiedErrorIsTransientOnSessionPaths() {
        struct Opaque: Error {}
        for path in [SessionOperationPath.refresh, .restore] {
            #expect(SessionFailureClass(classifying: mapSessionError(Opaque(), path: path)) == .transient)
        }
    }

    @Test("a degraded local mirror is its own class")
    func degradedMirrorIsLocalDegrade() {
        #expect(SessionFailureClass(classifying: LocalAuthDegraded(reason: .corruptTokenData)) == .localDegrade)
    }
}
