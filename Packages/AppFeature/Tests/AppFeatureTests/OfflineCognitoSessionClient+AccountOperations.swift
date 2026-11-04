import Foundation
@testable import AuthKit

/// `CognitoSessionClient` also carries the sign-up and password-reset requests
/// and the hosted-UI sign-in. This offline stand-in has no network, so each
/// fails exactly as its sign-in does.
extension OfflineCognitoSessionClient {
    func signUp(username: String, password: String, email: String, name: String?) async throws -> SignUpStep {
        throw URLError(.notConnectedToInternet)
    }

    func confirmSignUp(username: String, code: String) async throws {
        throw URLError(.notConnectedToInternet)
    }

    func resendCode(username: String) async throws {
        throw URLError(.notConnectedToInternet)
    }

    func resetPassword(username: String) async throws {
        throw URLError(.notConnectedToInternet)
    }

    func confirmResetPassword(username: String, newPassword: String, code: String) async throws {
        throw URLError(.notConnectedToInternet)
    }

    func signInWithHostedUI(_ provider: AuthProvider) async throws -> CognitoHostedUISignInOutcome {
        throw URLError(.notConnectedToInternet)
    }
}
