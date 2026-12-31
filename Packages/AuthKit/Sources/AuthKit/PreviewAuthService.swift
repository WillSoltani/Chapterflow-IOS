import CoreKit
import Foundation

// MARK: - Preview support

/// Returns a stub `AuthService` configured with dummy values for use in
/// SwiftUI `#Preview` contexts. Amplify is never configured, so auth
/// operations will throw — but previews only render UI, not execute flows.
@MainActor
func previewAuthService() -> AuthService {
    AuthService(config: AppConfig(
        apiBaseURL: "https://preview.example.com",
        cognitoRegion: "us-east-1",
        cognitoUserPoolID: "us-east-1_preview",
        cognitoClientID: "previewClientId"
    ))
}

/// A preview service whose configuration offers Apple and Google, so a preview
/// can draw the provider buttons. Real-looking values only: the gate refuses
/// placeholders, exactly as it does in a build.
@MainActor
func previewFederatedAuthService() -> AuthService {
    AuthService(config: AppConfig(
        apiBaseURL: "https://api.chapterflow.test",
        cognitoRegion: "us-east-1",
        cognitoUserPoolID: "us-east-1_PreviewPool",
        cognitoClientID: "previewclient1234",
        cognitoDomain: "auth.chapterflow.test",
        cognitoFederatedProviders: "SignInWithApple Google",
        cognitoSignInRedirectURI: "chapterflow://auth/callback",
        cognitoSignOutRedirectURI: "chapterflow://auth/signout",
        cognitoOAuthScopes: "openid email profile"
    ))
}

#if DEBUG
@MainActor
func previewAuthFlowModel(pendingEmail: String? = nil, federated: Bool = false) -> AuthFlowModel {
    let service = federated ? previewFederatedAuthService() : previewAuthService()
    return AuthFlowModel(
        authService: service,
        sessionManager: SessionManager(authService: service),
        pendingVerificationStore: PreviewPendingVerificationStore(email: pendingEmail)
    )
}

/// Answers with a fixed account and writes nothing, so a preview never touches
/// the device's real pending verification.
@MainActor
private struct PreviewPendingVerificationStore: PendingVerificationStoring {
    let email: String?

    func load() -> PendingVerification? { email.map { PendingVerification(username: "app-preview", email: $0) } }
    func save(_ pending: PendingVerification) {}
    func clear() {}
}
#endif
