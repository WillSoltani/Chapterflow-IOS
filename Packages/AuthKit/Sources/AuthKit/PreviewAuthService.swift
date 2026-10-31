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

@MainActor
func previewAuthFlowModel(pendingUsername: String? = nil) -> AuthFlowModel {
    let service = previewAuthService()
    return AuthFlowModel(
        authService: service,
        sessionManager: SessionManager(authService: service),
        pendingVerificationStore: PreviewPendingVerificationStore(username: pendingUsername)
    )
}

/// Answers with a fixed username and writes nothing, so a preview never touches
/// the device's real pending verification.
@MainActor
private struct PreviewPendingVerificationStore: PendingVerificationStoring {
    let username: String?

    func load() -> String? { username }
    func save(username: String) {}
    func clear() {}
}
