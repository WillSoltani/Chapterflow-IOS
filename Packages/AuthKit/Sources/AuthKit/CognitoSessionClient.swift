@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
@preconcurrency import AWSPluginsCore
import Foundation
import Persistence
#if os(iOS)
import UIKit
#endif

/// Immutable app-owned snapshot of Amplify session state.
struct CognitoSessionSnapshot: Sendable, Equatable {
    let isSignedIn: Bool
    let tokens: StoredTokens?
}

/// Immutable app-owned snapshot of Amplify's current user.
struct CognitoUserSnapshot: Sendable, Equatable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let userId: String
    let username: String
    let email: String?

    var description: String { "CognitoUserSnapshot(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["contents": "redacted"])
    }
}

enum CognitoSignInOutcome: Sendable, Equatable {
    case signedIn
    case resetPassword
    /// The account exists but its email was never confirmed. Amplify usually
    /// RETURNS this step instead of throwing: `UserPoolSignInHelper.validateError`
    /// turns `UserNotConfirmedException` into `nextStep: .confirmSignUp`
    /// (amplify-swift 2.58.4, `UserPoolSignInHelper.swift:62-65`).
    case confirmSignUp
    case additionalStepRequired

    init(_ result: AuthSignInResult) {
        if result.isSignedIn {
            self = .signedIn
            return
        }
        switch result.nextStep {
        case .resetPassword:
            self = .resetPassword
        case .confirmSignUp:
            self = .confirmSignUp
        default:
            self = .additionalStepRequired
        }
    }
}

/// How the Cognito hosted UI (`signInWithWebUI`) ended.
enum CognitoHostedUISignInOutcome: Sendable, Equatable {
    case signedIn
    /// The reader closed the web sheet. Not a failure: nothing changed.
    case cancelled
    /// Amplify returned without a session (a further step this app does not run).
    case notSignedIn
}

enum CognitoSignOutOutcome: Sendable, Equatable {
    case signedOutLocally
    case failedLocally
}

/// Narrow seam around every Amplify Auth operation AuthKit performs: the ones
/// that establish session truth, and the sign-up and password-reset requests
/// that share their error mapping.
protocol CognitoSessionClient: Sendable {
    func signIn(username: String, password: String) async throws -> CognitoSignInOutcome
    func fetchSession(forceRefresh: Bool) async throws -> CognitoSessionSnapshot
    func currentUser() async throws -> CognitoUserSnapshot
    func signOut() async -> CognitoSignOutOutcome

    /// Federated sign-in through the Cognito hosted UI for `provider`. A
    /// cancelled web sheet is the `.cancelled` outcome, never a thrown error.
    func signInWithHostedUI(_ provider: AuthProvider) async throws -> CognitoHostedUISignInOutcome

    func signUp(username: String, password: String, email: String, name: String?) async throws -> SignUpStep
    func confirmSignUp(username: String, code: String) async throws
    func resendCode(username: String) async throws
    func resetPassword(username: String) async throws
    func confirmResetPassword(username: String, newPassword: String, code: String) async throws
}

struct AmplifyCognitoSessionClient: CognitoSessionClient, Sendable {
    func signIn(username: String, password: String) async throws -> CognitoSignInOutcome {
        CognitoSignInOutcome(try await Amplify.Auth.signIn(username: username, password: password))
    }

    func fetchSession(forceRefresh: Bool) async throws -> CognitoSessionSnapshot {
        let options = AuthFetchSessionRequest.Options(forceRefresh: forceRefresh)
        let session = try await Amplify.Auth.fetchAuthSession(options: options)
        guard session.isSignedIn else {
            return CognitoSessionSnapshot(isSignedIn: false, tokens: nil)
        }
        guard let provider = session as? AuthCognitoTokensProvider else {
            return CognitoSessionSnapshot(isSignedIn: true, tokens: nil)
        }
        let amplifyTokens = try provider.getCognitoTokens().get()
        guard let expiry = cognitoTokenExpiry(from: amplifyTokens.idToken) else {
            return CognitoSessionSnapshot(isSignedIn: true, tokens: nil)
        }
        return CognitoSessionSnapshot(
            isSignedIn: true,
            tokens: StoredTokens(
                idToken: amplifyTokens.idToken,
                accessToken: amplifyTokens.accessToken,
                refreshToken: amplifyTokens.refreshToken,
                expiresAt: expiry
            )
        )
    }

    func currentUser() async throws -> CognitoUserSnapshot {
        let user = try await Amplify.Auth.getCurrentUser()
        return CognitoUserSnapshot(userId: user.userId, username: user.username, email: nil)
    }

    func signOut() async -> CognitoSignOutOutcome {
        guard let result = await Amplify.Auth.signOut() as? AWSCognitoSignOutResult,
              result.signedOutLocally else {
            return .failedLocally
        }
        return .signedOutLocally
    }

    func signInWithHostedUI(_ provider: AuthProvider) async throws -> CognitoHostedUISignInOutcome {
        let anchor = await Self.presentationAnchor()
        // A private web session: no Safari cookies are shared or kept, so
        // Amplify's sign-out never opens a Cognito logout sheet the reader could
        // dismiss (`InitiateSignOut` skips it for private sessions), and each
        // sign-in really asks the provider.
        let options = AuthWebUISignInRequest.Options(
            pluginOptions: AWSAuthWebUISignInOptions(preferPrivateSession: true)
        )
        do {
            // Amplify maps its provider to Cognito's `identity_provider`
            // (`SignInWithApple`, `Google`; `AuthProvider+Cognito.swift`). Its
            // type shares AuthKit's name, so each case is spelled where the
            // parameter type resolves it.
            let result: AuthSignInResult
            switch provider {
            case .apple:
                result = try await Amplify.Auth.signInWithWebUI(for: .apple, presentationAnchor: anchor, options: options)
            case .google:
                result = try await Amplify.Auth.signInWithWebUI(for: .google, presentationAnchor: anchor, options: options)
            }
            return result.isSignedIn ? .signedIn : .notSignedIn
        } catch let error as AuthError where AmplifyFailureShape.cognitoCause(of: error) == .userCancelled {
            return .cancelled
        }
    }

    /// The key window the web sheet presents over. `nil` lets Amplify use its
    /// own anchor (the only answer on macOS, where AuthKit's tests run).
    @MainActor
    private static func presentationAnchor() -> AuthUIPresentationAnchor? {
        #if os(iOS)
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        #else
        nil
        #endif
    }

    func signUp(username: String, password: String, email: String, name: String?) async throws -> SignUpStep {
        var attributes = [AuthUserAttribute(.email, value: email)]
        if let name, !name.isEmpty {
            attributes.append(AuthUserAttribute(.name, value: name))
        }
        let options = AuthSignUpRequest.Options(userAttributes: attributes)
        let result = try await Amplify.Auth.signUp(username: username, password: password, options: options)
        return result.isSignUpComplete ? .done : .confirmationRequired
    }

    func confirmSignUp(username: String, code: String) async throws {
        _ = try await Amplify.Auth.confirmSignUp(for: username, confirmationCode: code)
    }

    func resendCode(username: String) async throws {
        _ = try await Amplify.Auth.resendSignUpCode(for: username)
    }

    func resetPassword(username: String) async throws {
        _ = try await Amplify.Auth.resetPassword(for: username)
    }

    func confirmResetPassword(username: String, newPassword: String, code: String) async throws {
        try await Amplify.Auth.confirmResetPassword(for: username, with: newPassword, confirmationCode: code)
    }
}

func cognitoTokenExpiry(from token: String) -> Date? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var payload = String(parts[1])
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let remainder = payload.count % 4
    if remainder != 0 {
        payload += String(repeating: "=", count: 4 - remainder)
    }
    struct ExpiryClaims: Decodable { let exp: Double }
    guard let data = Data(base64Encoded: payload),
          let claims = try? JSONDecoder().decode(ExpiryClaims.self, from: data),
          claims.exp.isFinite,
          claims.exp > 0 else {
        return nil
    }
    return Date(timeIntervalSince1970: claims.exp)
}

struct VerifiedSession: Sendable, Equatable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let identity: SessionIdentity
    let tokens: StoredTokens
    /// The clock skew measured from these tokens when Cognito just minted them
    /// (sign-in, forced refresh); `nil` for a restored, possibly cached token,
    /// which measures nothing (SKEW).
    var measuredFreshness: TokenFreshness?

    var description: String { "VerifiedSession(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["contents": "redacted"])
    }
}
