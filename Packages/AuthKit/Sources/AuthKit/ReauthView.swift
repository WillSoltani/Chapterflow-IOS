import DesignSystem
import Persistence
import SwiftUI

/// The in-session step-up form (STEPUP, OD-13): confirms the SAME account in
/// place, by its password or through its own provider, as the session's token
/// names it. The app's Reauth sheet draws it, and so does a surface that is
/// already a sheet (the delete sheet), where the app's sheet cannot present.
///
/// It says, before the reader acts, what the provider forces on it: Cognito
/// cannot check a password without leaving the current session first, so a
/// confirmation that fails signs the reader out (O2 Q1).
public struct StepUpReauthenticationForm: View {
    let sessionManager: SessionManager
    /// The surface drawing this form. A confirmation resumes the waiters that
    /// surface hosts; one hosted somewhere else in place never replays for it.
    let presentation: StepUpPresentation
    let onCancel: () -> Void
    @State private var password = ""

    public init(
        sessionManager: SessionManager,
        presentation: StepUpPresentation = .sheet,
        onCancel: @escaping () -> Void = {}
    ) {
        self.sessionManager = sessionManager
        self.presentation = presentation
        self.onCancel = onCancel
    }

    private var isVerifying: Bool { sessionManager.stepUpAttempt == .verifying }

    public var body: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            switch sessionManager.stepUpMethod {
            case .password(let email):
                Text("Enter the password for \(email) to continue.")
                    .font(.cf(.subhead))
                // "Your password", not "Password": the bare key is LogInView's,
                // which still reaches a `String` and is recorded as uncatalogued
                // (`LocalizationComponentGuardTests.droppedButStillRenderedRegister`).
                SecureField("Your password", text: $password)
                    #if os(iOS)
                    .textContentType(.password)
                    #endif
                    .submitLabel(.continue)
                    .onSubmit(confirmPassword)
                    .disabled(isVerifying)
                    .accessibilityLabel("Your password")
                    .accessibilityIdentifier("stepUp.password")
                Button(action: confirmPassword) {
                    Text("Continue").frame(maxWidth: .infinity, minHeight: Space.xxxl)
                }
                .buttonStyle(.borderedProminent)
                .disabled(password.isEmpty || isVerifying)
                .accessibilityIdentifier("stepUp.continue")
                consumptionNotice
            case .provider(let provider):
                Text("Confirm it's you with \(provider.displayName) to continue.")
                    .font(.cf(.subhead))
                Button {
                    Task { await submitProvider() }
                } label: {
                    Text("Continue with \(provider.displayName)").frame(maxWidth: .infinity, minHeight: Space.xxxl)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isVerifying)
                .accessibilityIdentifier("stepUp.provider")
                consumptionNotice
            case .unavailable:
                Text("This account can't be confirmed here. Sign out, then sign in again to continue.")
                    .font(.cf(.subhead))
            }

            if isVerifying {
                ProgressView("Confirming…")
                    .frame(maxWidth: .infinity)
            } else if case .failed(let message) = sessionManager.stepUpAttempt {
                Text(message)
                    .font(.cf(.footnote))
                    .foregroundStyle(Color.cfStateDanger)
            }

            Button("Cancel", role: .cancel) {
                sessionManager.cancelStepUp()
                onCancel()
            }
            .frame(maxWidth: .infinity)
            .disabled(isVerifying)
            .accessibilityHint("Closes this without confirming. Nothing is changed.")
        }
    }

    private var consumptionNotice: some View {
        Text("If it can't be confirmed, you'll be signed out and can sign in again.")
            .font(.cf(.footnote))
            .foregroundStyle(.secondary)
    }

    private func confirmPassword() {
        guard !password.isEmpty, !isVerifying else { return }
        let entered = password
        password = ""
        Task { await submitPassword(entered) }
    }

    /// The password confirmation the form's Continue button and Return key
    /// send, on this form's own surface: the session resumes the waiters that
    /// surface hosts (an in-place surface's included) and no other.
    func submitPassword(_ entered: String) async {
        await sessionManager.reauthenticate(password: entered, on: presentation)
    }

    /// The provider confirmation the form's provider button sends, on this
    /// form's own surface (see ``submitPassword(_:)``).
    func submitProvider() async {
        await sessionManager.reauthenticateWithProvider(on: presentation)
    }
}

/// The app's Reauth sheet: the step-up form, and a sign-out the composition
/// root routes through its sign-out transaction (REAUTH-SIGNOUT, CL-090), so a
/// sign-out that fails is reported and this surface stays.
public struct ReauthView: View {
    let sessionManager: SessionManager
    let onSignOut: () async -> Void
    let onDismiss: () -> Void
    @State private var isSigningOut = false

    public init(
        sessionManager: SessionManager,
        onSignOut: @escaping () async -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.sessionManager = sessionManager
        self.onSignOut = onSignOut
        self.onDismiss = onDismiss
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: .cfSpacing24) {
                Image(systemName: "lock.shield")
                    .font(.cf(.display))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                VStack(spacing: .cfSpacing8) {
                    Text("Confirm it's you")
                        .font(.cf(.title))
                        .accessibilityAddTraits(.isHeader)
                    Text("This needs a recent sign-in. Confirm who you are to finish what you started.")
                        .font(.cf(.subhead))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if sessionManager.authState == .reauthRequired {
                    StepUpReauthenticationForm(sessionManager: sessionManager, onCancel: onDismiss)
                } else {
                    // A sign-out from here failed and handed the session back:
                    // nothing is left to confirm, only the sign-out to retry.
                    Button("Not now", role: .cancel, action: onDismiss)
                        .disabled(isSigningOut)
                }

                Button(role: .destructive) {
                    isSigningOut = true
                    Task {
                        await onSignOut()
                        isSigningOut = false
                    }
                } label: {
                    if isSigningOut {
                        ProgressView()
                    } else {
                        Text("Sign Out")
                    }
                }
                .disabled(isSigningOut || sessionManager.stepUpAttempt == .verifying)
                .accessibilityHint("Signs out of this account on this device")

                Spacer()
            }
            .padding()
            .navigationTitle("Security Check")
            .toolbarTitleDisplayMode(.inline)
        }
    }
}

extension AuthProvider {
    /// The provider's name as the reader knows it.
    var displayName: String {
        switch self {
        case .apple: "Apple"
        case .google: "Google"
        }
    }
}

#if DEBUG
#Preview("ReauthView") {
    ReauthView(
        sessionManager: SessionManager(tokenStore: InMemoryTokenStore()),
        onSignOut: {},
        onDismiss: {}
    )
}

#Preview("Step-up form") {
    StepUpReauthenticationForm(sessionManager: SessionManager(tokenStore: InMemoryTokenStore()))
        .padding()
}
#endif
