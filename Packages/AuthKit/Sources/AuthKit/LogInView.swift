#if os(iOS)
import DesignSystem
import SwiftUI

public struct LogInView: View {
    @Bindable var model: AuthFlowModel

    public var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 8) {
                    Text("Welcome Back")
                        .font(.title2.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Sign in to continue reading.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)

                VStack(spacing: 16) {
                    AuthTextField(
                        "Email",
                        text: $model.logInEmail,
                        keyboardType: .emailAddress,
                        textContentType: .emailAddress,
                        autocapitalization: .never
                    )

                    AuthSecureField(
                        "Password",
                        text: $model.logInPassword,
                        textContentType: .password
                    )
                }

                CFPrimaryButton("Log In", isLoading: model.isLoading) {
                    model.performLogIn()
                }
                .disabled(
                    model.logInEmail.isEmpty
                        || model.logInPassword.isEmpty
                        || model.isLoading
                )

                Button {
                    model.navigate(to: .forgotPassword)
                } label: {
                    Text("Forgot password?")
                        .font(.subheadline)
                        .cfTapTarget()
                }
                .disabled(model.isLoading)

                FederatedSignInButtons(
                    providers: model.federatedProviders,
                    isLoading: model.isLoading,
                    signIn: model.performFederatedSignIn
                )
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 40)
        }
        .navigationTitle("Log In")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#if DEBUG
#Preview("Log In") {
    NavigationStack {
        LogInView(model: previewAuthFlowModel())
    }
}
#Preview("Log In, Apple and Google configured") {
    NavigationStack {
        LogInView(model: previewAuthFlowModel(federated: true))
    }
}
#endif
#endif // os(iOS)
