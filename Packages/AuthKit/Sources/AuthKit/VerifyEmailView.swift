#if os(iOS)
import DesignSystem
import SwiftUI

public struct VerifyEmailView: View {
    @Bindable var model: AuthFlowModel

    public var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 12) {
                    Image(systemName: "envelope.badge.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)

                    Text("Check Your Email")
                        .font(.title2.weight(.bold))
                        .accessibilityAddTraits(.isHeader)

                    // True on every way here: Cognito emailed a code at sign-up,
                    // and a failed log-in or a relaunch sends none of its own.
                    Text("Enter the 6-digit code we emailed to\n**\(model.pendingUsername)**")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 8)

                VerificationCodeField(code: $model.verifyCode)

                CFPrimaryButton("Verify Email", isLoading: model.isLoading) {
                    model.performConfirmEmail()
                }
                .disabled(model.verifyCode.count < 6 || model.isLoading)

                VStack(spacing: 4) {
                    Text("Didn't receive a code?")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button {
                        model.performResendCode()
                    } label: {
                        Text("Resend code")
                            .font(.subheadline)
                            .cfTapTarget()
                    }
                    .disabled(model.isLoading)
                }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 40)
        }
        .navigationTitle("Verify Email")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#if DEBUG
#Preview("Verify Email") {
    NavigationStack {
        VerifyEmailView(model: previewAuthFlowModel(pendingUsername: "you@example.com"))
    }
}
#endif
#endif // os(iOS)
