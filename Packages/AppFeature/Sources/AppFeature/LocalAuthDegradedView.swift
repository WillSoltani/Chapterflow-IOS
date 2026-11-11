import AuthKit
import DesignSystem
import Persistence
import SwiftUI

// The auth-gated root's two session-recovery surfaces: the degraded token
// mirror (DEGRADE, CL-031) and the Reauth sheet (STEPUP, REAUTH-SIGNOUT).
// They live here because `AppRootView.swift` sits at the 600-line limit.

// MARK: - Degraded token mirror

/// What the reader is told when the device's saved sign-in cannot be read
/// (D2-CORRUPTION-POLICY = READ_ONLY_DEGRADE_CONSENTED_RESET). Each reason says
/// what was measured, and nothing the app did not see.
enum LocalAuthDegradedContent {
    static let title: LocalizedStringResource = "Sign in again"
    static let action: LocalizedStringResource = "Sign In Again"

    static func message(for reason: LocalAuthDegradeReason?) -> LocalizedStringResource {
        switch reason {
        case .corruptTokenData?:
            "Your saved sign-in on this device is damaged and can't be used. Sign in again to keep going. Your books and anything waiting to sync stay on this device."
        case .unreadableKeychain?:
            "This device couldn't read your saved sign-in. Sign in again to keep going. Your books and anything waiting to sync stay on this device."
        case nil:
            "Your saved sign-in on this device can't be used. Sign in again to keep going."
        }
    }
}

/// Blocks the signed-in shell while the token mirror is degraded, and offers
/// exactly one action: the consented reset that ends at the sign-in screen.
struct LocalAuthDegradedView: View {
    let reason: LocalAuthDegradeReason?
    let onSignInAgain: () async -> Void
    @State private var isResetting = false

    var body: some View {
        VStack(spacing: .cfSpacing24) {
            Spacer()
            Image(systemName: "key.slash")
                .font(.cf(.display))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(spacing: .cfSpacing8) {
                Text(LocalAuthDegradedContent.title)
                    .font(.cf(.title))
                    .accessibilityAddTraits(.isHeader)
                Text(LocalAuthDegradedContent.message(for: reason))
                    .font(.cf(.subhead))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button {
                isResetting = true
                Task {
                    await onSignInAgain()
                    isResetting = false
                }
            } label: {
                Text(LocalAuthDegradedContent.action)
                    .frame(maxWidth: .infinity, minHeight: Space.xxxl)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isResetting)
            .accessibilityHint("Clears the saved sign-in on this device and opens sign-in")
            Spacer()
        }
        .padding(.horizontal, .cfSpacing32)
    }
}

#Preview("Degraded sign-in") {
    LocalAuthDegradedView(reason: .corruptTokenData, onSignInAgain: {})
}

// MARK: - Reauth surface

/// The Reauth surface's presentation and actions as the shell composes them.
/// Its sign-out is the coordinator's transaction, never `SessionManager`'s
/// own, so a sign-out that fails is reported (REAUTH-SIGNOUT, invariant 16).
@MainActor
struct ReauthSurfaceActions {
    let model: AppModel

    var isPresented: Bool { model.presentsReauthSurface }
    func signOut() async { await model.signOutFromReauthSurface() }
    func dismiss() { model.dismissReauthSurface() }
}

extension View {
    /// The app's Reauth sheet over the signed-in shell. A sign-out failure is
    /// reported on the sheet itself: an alert on the shell cannot present over
    /// it.
    func reauthSurface(model: AppModel) -> some View {
        let surface = ReauthSurfaceActions(model: model)
        return sheet(isPresented: Binding(
            get: { surface.isPresented },
            set: { if !$0 { surface.dismiss() } }
        )) {
            ReauthView(
                sessionManager: model.session,
                onSignOut: { await surface.signOut() },
                onDismiss: { surface.dismiss() }
            )
            .interactiveDismissDisabled(true)
            .alert(
                SignOutFailureContent.heading,
                isPresented: Binding(
                    get: { model.showsSignOutFailure },
                    set: { if !$0 { model.dismissSignOutFailure() } }
                )
            ) {
                Button(SignOutFailureContent.retryAction) {
                    model.dismissSignOutFailure()
                    Task { await surface.signOut() }
                }
                Button(SignOutFailureContent.cancelAction, role: .cancel) {
                    model.dismissSignOutFailure()
                }
            } message: {
                Text(SignOutFailureContent.message)
            }
        }
    }
}
