#if os(iOS)
import DesignSystem
import SwiftUI

/// The brand landing screen — the root of the `AuthFlowView` navigation stack.
///
/// Apple and Google appear only when the build configures the Cognito hosted
/// UI (``FederatedSignInAvailability``); otherwise this is the email-only
/// screen. Every path commits through the one `SessionManager`.
public struct WelcomeView: View {
    @Bindable var model: AuthFlowModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The terminal state of the account-deletion and deactivation flows: signed
    /// out, back at the entry surface, told plainly what happened.
    private func lifecycleNoticeBanner(_ notice: AccountLifecycleNotice) -> some View {
        VStack(spacing: 10) {
            Text(notice.message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isStaticText)
            Button("OK") { model.dismissLifecycleNotice() }
                .font(.footnote.weight(.semibold))
                .accessibilityLabel("Dismiss the confirmation")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
    }

    /// What the last sign-out kept on this device because it had not synced
    /// (D2-UNSYNCED-SIGNOUT): shown once, and only for a measured nonzero count.
    private func unsyncedRetentionBanner(_ count: Int) -> some View {
        VStack(spacing: 10) {
            Text("Not yet synced: ^[\(count) change](inflect: true) from your last session, kept on this device for that account.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("OK") { model.dismissUnsyncedRetentionWarning() }
                .font(.footnote.weight(.semibold))
                .accessibilityLabel("Dismiss the unsynced changes notice")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
    }

    /// The way back to the code screen for a person who signed up and never
    /// entered their code. They would otherwise be locked out of a new account.
    private var pendingVerificationEntry: some View {
        VStack(spacing: 4) {
            Button {
                model.openPendingVerification()
            } label: {
                Text("Verify your email")
                    .font(.subheadline)
                    .cfTapTarget()
            }
            .disabled(model.isLoading)
            .accessibilityValue(model.pendingUsername)

            Text(model.pendingUsername)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Button {
                model.dismissPendingVerification()
            } label: {
                Text("Dismiss")
                    .font(.footnote.weight(.semibold))
                    .cfTapTarget()
            }
            .disabled(model.isLoading)
            .accessibilityLabel("Dismiss the email verification reminder")
        }
        .frame(maxWidth: .infinity)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Spacer()

            // Brand mark
            VStack(spacing: 20) {
                Image(systemName: "book.closed.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text("ChapterFlow")
                        .font(.largeTitle.weight(.bold))
                        .accessibilityAddTraits(.isHeader)

                    // When triggered from an auth gate, show contextual copy;
                    // otherwise show the generic tagline.
                    if let ctx = model.gateContext {
                        Text(ctx)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                    } else {
                        Text("Learn more from every book.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let notice = model.lifecycleNotice {
                lifecycleNoticeBanner(notice)
                    .padding(.top, 32)
            }

            if let count = model.unsyncedRetainedWriteCount {
                unsyncedRetentionBanner(count)
                    .padding(.top, 16)
            }

            Spacer().frame(height: 60)

            // Sign-in actions
            VStack(spacing: 14) {
                if model.hasPendingVerification {
                    pendingVerificationEntry
                }

                FederatedSignInButtons(
                    providers: model.federatedProviders,
                    isLoading: model.isLoading,
                    signIn: model.performFederatedSignIn
                )

                CFPrimaryButton("Create an account") {
                    model.navigate(to: .signUp)
                }
                .disabled(model.isLoading)

                Button {
                    var transaction = Transaction()
                    transaction.disablesAnimations = reduceMotion
                    withTransaction(transaction) {
                        model.navigate(to: .logIn)
                    }
                } label: {
                    Text("Already have an account? Log in")
                        .font(.subheadline)
                        .cfTapTarget()
                }
                .disabled(model.isLoading)
            }

            if model.isLoading {
                ProgressView()
                    .padding(.top, 12)
            }

            // "Browse without account" — only shown on the initial welcome screen,
            // not when invoked from an auth gate (where the guest is already browsing).
            if let browse = model.onBrowseAsGuest, model.gateContext == nil {
                Button {
                    browse()
                } label: {
                    Text("Browse without account")
                        .font(.subheadline)
                        .cfTapTarget()
                }
                .disabled(model.isLoading)
                .padding(.top, 8)
                .accessibilityLabel("Continue browsing without creating an account")
            }

            Spacer()
            Spacer()
        }
        .padding(.horizontal, 32)
        .navigationTitle("")
        .toolbar(.hidden, for: .navigationBar)
    }
}

#if DEBUG
#Preview("Welcome") {
    WelcomeView(model: previewAuthFlowModel())
}

#Preview("Welcome, Apple and Google configured") {
    WelcomeView(model: previewAuthFlowModel(federated: true))
}

#Preview("Welcome, verification pending") {
    WelcomeView(model: previewAuthFlowModel(pendingUsername: "you@example.com"))
}
#endif
#endif // os(iOS)
