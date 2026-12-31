@preconcurrency import Amplify
import AWSCognitoAuthPlugin
import CoreKit
import Foundation
import Persistence

/// Amplify-backed authentication operations.
///
/// `AuthService` proves session evidence but never publishes app auth state and
/// never writes the token mirror. `SessionManager` is the only lifecycle
/// authority and the only production mirror writer.
@MainActor
public final class AuthService {
    let tokenStore: any TokenStoring

    /// The configuration Amplify and the provider gate read: the value this
    /// service was given, with the hosted-UI keys of `hostedUISource` when it
    /// carries none (see `init(config:tokenStore:)`).
    let config: AppConfig
    let sessionClient: any CognitoSessionClient
    let sessionRecords: SessionEndRecords
    /// The external providers this build may offer (OD-12). Empty unless the
    /// hosted UI is completely configured.
    public let federatedSignIn: FederatedSignInAvailability

    /// The production service.
    ///
    /// The composition root passes the validated value, and `validate()`
    /// normalizes only the five required values, so that value carries no
    /// hosted-UI key. The keys are therefore read from the configuration they
    /// came from, the main bundle's Info.plist (the bundle `AppConfig.fromInfoPlist()`
    /// reads at launch); a `config` that carries any keeps its own.
    public convenience init(config: AppConfig, tokenStore: (any TokenStoring)? = nil) {
        self.init(
            config: config,
            tokenStore: tokenStore ?? TokenStore(),
            sessionClient: AmplifyCognitoSessionClient(),
            sessionRecords: .device(),
            hostedUISource: AppConfig.fromInfoPlist(.main)
        )
    }

    init(
        config: AppConfig,
        tokenStore: any TokenStoring,
        sessionClient: any CognitoSessionClient,
        sessionRecords: SessionEndRecords = .inert,
        hostedUISource: AppConfig? = nil
    ) {
        let effective = hostedUISource.map(config.carryingHostedUIKeys(from:)) ?? config
        self.config = effective
        self.tokenStore = tokenStore
        self.sessionClient = sessionClient
        self.sessionRecords = sessionRecords
        self.federatedSignIn = FederatedSignInAvailability(config: effective)
    }

    /// Configures the one Amplify/Cognito session implementation.
    public func configure() throws {
        try AmplifyConfigurator.configure(with: config)
    }

    /// Creates an account. `username` must be random: nobody chooses or sees it.
    public func signUp(
        username: String,
        password: String,
        email: String,
        name: String? = nil
    ) async throws -> SignUpStep {
        do {
            return try await sessionClient.signUp(username: username, password: password, email: email, name: name)
        } catch let error as AuthError where AmplifyFailureShape.cognitoCause(of: error) == .usernameExists {
            // Nobody else can hold a random username, so an earlier copy of this
            // very request took it: its answer was lost and the SDK asked again.
            return .confirmationRequired
        } catch {
            throw mapAuthRequestError(error, path: .accountRequest)
        }
    }

    public func confirmSignUp(username: String, code: String) async throws {
        do {
            try await sessionClient.confirmSignUp(username: username, code: code)
        } catch {
            throw mapAuthRequestError(error, path: .confirmSignUp)
        }
    }

    public func resendCode(username: String) async throws {
        do {
            try await sessionClient.resendCode(username: username)
        } catch {
            throw mapAuthRequestError(error, path: .accountRequest)
        }
    }

    public func forgotPassword(username: String) async throws {
        do {
            try await sessionClient.resetPassword(username: username)
        } catch {
            throw mapAuthRequestError(error, path: .accountRequest)
        }
    }

    public func confirmForgotPassword(
        username: String,
        newPassword: String,
        code: String
    ) async throws {
        do {
            try await sessionClient.confirmResetPassword(username: username, newPassword: newPassword, code: code)
        } catch {
            throw mapAuthRequestError(error, path: .accountRequest)
        }
    }

    // MARK: - Session operations consumed only by SessionManager

    func signIn(username: String, password: String) async throws -> VerifiedSession {
        do {
            switch try await sessionClient.signIn(username: username, password: password) {
            case .signedIn:
                return try await requireVerifiedSession(forceRefresh: false)
            case .resetPassword:
                throw AppError.invalidInput(String(localized: "Your password must be reset before signing in."))
            case .confirmSignUp:
                throw AppError.userNotConfirmed
            case .additionalStepRequired:
                throw AppError.server(
                    code: "sign_in_step_required",
                    message: "An additional step is required to complete sign-in.",
                    requestId: nil
                )
            }
        } catch {
            throw mapAuthRequestError(error, path: .signIn)
        }
    }

    /// Federated sign-in through the Cognito hosted UI. Proves the session
    /// exactly as email sign-in does (`verify`: the token subject must be the
    /// current user's) and returns it for `SessionManager` to commit, or `nil`
    /// when the reader closed the web sheet. A provider the build does not
    /// offer fails closed before Cognito is touched.
    func signIn(with provider: AuthProvider) async throws -> VerifiedSession? {
        guard federatedSignIn.offers(provider) else { throw AuthProviderError.unavailable(provider) }
        do {
            switch try await sessionClient.signInWithHostedUI(provider) {
            case .signedIn:
                return try await requireVerifiedSession(forceRefresh: false)
            case .cancelled:
                return nil
            case .notSignedIn:
                // No session to prove; SessionManager ends signed out.
                throw AppError.authServiceFailure
            }
        } catch let error as AuthError where AmplifyFailureShape.cognitoCause(of: error) == .userCancelled {
            // The same cancel, if it ever arrives thrown rather than returned.
            return nil
        } catch {
            throw mapAuthRequestError(error, path: .signIn)
        }
    }

    /// Restores Amplify's session, judging a possibly cached token by the
    /// `freshness` this run already measured (SKEW). A token that clock calls
    /// expired is either really expired or the device clock runs ahead; only a
    /// token Cognito mints now can tell, so restoration asks for one.
    func restoreSession(freshness: TokenFreshness = TokenFreshness()) async throws -> VerifiedSession? {
        do {
            let snapshot = try await sessionClient.fetchSession(forceRefresh: false)
            guard snapshot.isSignedIn else { return nil }
            if let tokens = snapshot.tokens, freshness.hasExpired(idToken: tokens.idToken) {
                return try await requireVerifiedSession(forceRefresh: true)
            }
            return try await verify(snapshot, knownFreshness: freshness)
        } catch {
            throw mapAuthRequestError(error, path: .restore)
        }
    }

    func refreshSession() async throws -> VerifiedSession {
        do {
            return try await requireVerifiedSession(forceRefresh: true)
        } catch {
            throw mapAuthRequestError(error, path: .refresh)
        }
    }

    func signOut() async -> CognitoSignOutOutcome {
        await sessionClient.signOut()
    }

    private func requireVerifiedSession(forceRefresh: Bool) async throws -> VerifiedSession {
        let snapshot = try await sessionClient.fetchSession(forceRefresh: forceRefresh)
        guard snapshot.isSignedIn else { throw AppError.unauthenticated }
        return try await verify(snapshot)
    }

    /// Verifies Amplify's session evidence. With no `knownFreshness` the token
    /// is one Cognito just minted (sign-in, forced refresh), so its `iat`
    /// measures the device clock's skew and the token is judged on Cognito's
    /// clock (SKEW, Invariant 17); a restored, possibly cached token is judged
    /// by the skew this run already measured, never by its own claims.
    private func verify(
        _ snapshot: CognitoSessionSnapshot,
        knownFreshness: TokenFreshness? = nil
    ) async throws -> VerifiedSession {
        let receivedAt = Date()
        guard snapshot.isSignedIn, let tokens = snapshot.tokens,
              let tokenExpiry = cognitoTokenExpiry(from: tokens.idToken) else {
            throw AppError.unauthenticated
        }
        let freshness = knownFreshness
            ?? TokenFreshness(measuringFreshlyMinted: tokens.idToken, receivedAt: receivedAt)
        guard tokenExpiry > freshness.serverNow(atDeviceTime: receivedAt),
              abs(tokenExpiry.timeIntervalSince(tokens.expiresAt)) < 1,
              let profile = UserProfile.from(idToken: tokens.idToken),
              let tokenIdentity = SessionIdentity(
                  subject: profile.sub,
                  username: nil,
                  email: profile.email,
                  source: .cognitoUserPool
              ) else {
            throw AppError.unauthenticated
        }

        let currentUser = try await sessionClient.currentUser()
        guard let identity = SessionIdentity(
            subject: currentUser.userId,
            username: currentUser.username,
            email: currentUser.email ?? (profile.email.isEmpty ? nil : profile.email),
            source: .cognitoUserPool
        ), identity.subject == tokenIdentity.subject else {
            throw AppError.unauthenticated
        }

        return VerifiedSession(
            identity: identity,
            tokens: tokens,
            measuredFreshness: knownFreshness == nil ? freshness : nil
        )
    }
}

/// The one Amplify-to-app mapping behind sign-in, sign-up, confirm, resend,
/// forgot and reset. A Cognito failure is read from the typed
/// `AWSCognitoAuthError` inside `AuthError.service`, never from text: Amplify's
/// descriptions are prose and never name the exception.
func mapAmplifyError(_ error: AuthError) -> AppError {
    // Typed network branch (NETMAP): Amplify's offline shape is `.offline`,
    // never the generic "couldn't complete sign-in" server error, so every
    // screen's offline fallback and the outbox's retry path see it.
    if AmplifyFailureShape.isNetworkUnavailable(error) { return .offline }
    switch error {
    case .notAuthorized:
        return .invalidInput(String(localized: "The email or password is incorrect."))
    case .sessionExpired:
        return .reauthRequired
    case .signedOut:
        return .unauthenticated
    case .service:
        return AmplifyFailureShape.cognitoCause(of: error).flatMap(mapCognitoError) ?? .authServiceFailure
    case .validation:
        return .invalidInput(String(localized: "Check your sign-in details and try again."))
    case .configuration:
        return .server(
            code: "amplify_config",
            message: String(localized: "Sign-in is temporarily unavailable."),
            requestId: nil
        )
    default:
        return .server(
            code: "auth_error",
            message: String(localized: "We couldn't complete sign-in. Please try again."),
            requestId: nil
        )
    }
}

/// The message each recognised Cognito failure earns, or `nil` for a case that
/// only the generic sentence can describe.
private func mapCognitoError(_ error: AWSCognitoAuthError) -> AppError? {
    switch error {
    case .codeMismatch:
        return .invalidInput(String(localized: "The verification code is incorrect. Please try again."))
    case .codeExpired:
        return .invalidInput(String(localized: "The verification code has expired. Please request a new one."))
    case .usernameExists, .aliasExists:
        return .invalidInput(String(localized: "An account with this email already exists."))
    case .invalidPassword:
        return .invalidInput(PasswordStrength.rules)
    case .userNotFound:
        return .invalidInput(String(localized: "We couldn't find an account with this email."))
    case .userNotConfirmed:
        return .userNotConfirmed
    case .limitExceeded, .limitExceededException, .requestLimitExceeded, .failedAttemptsLimitExceeded:
        return .rateLimited(retryAfter: nil)
    case .codeDelivery:
        return .invalidInput(String(localized: "We couldn't send the code. Check the email address and try again."))
    case .passwordResetRequired:
        return .invalidInput(String(localized: "Your password must be reset before signing in."))
    case .invalidParameter:
        return .invalidInput(String(localized: "Check your sign-in details and try again."))
    case .errorLoadingUI:
        return .server(
            code: "hosted_ui_unavailable",
            message: String(localized: "We couldn't open the sign-in page. Please try again."),
            requestId: nil
        )
    default:
        return nil
    }
}
