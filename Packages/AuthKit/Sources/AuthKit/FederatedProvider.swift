import CoreKit
import Foundation

// MARK: - Availability gate (FEDERATED, OD-12, OD-38)

/// Which external providers the sign-in screens may draw, decided once from the
/// build configuration.
///
/// A provider is offered only when the Cognito hosted UI is completely and
/// really configured (``AppConfig/cognitoHostedUI``) and the app client names
/// it. Google is never offered without Apple (App Store Guideline 4.8): a
/// configuration that names Google alone offers nothing. With nothing
/// configured, which is every build until the keys are wired, the list is empty,
/// Amplify gets no OAuth block, and no code path can reach the hosted UI.
public struct FederatedSignInAvailability: Sendable, Equatable {
    /// The providers to draw, Apple first.
    public let providers: [AuthProvider]
    /// The hosted UI the providers run through; `nil` exactly when `providers`
    /// is empty.
    let hostedUI: CognitoHostedUISettings?

    public static let none = FederatedSignInAvailability(providers: [], hostedUI: nil)

    public init(config: AppConfig) {
        guard let settings = config.cognitoHostedUI else {
            self = .none
            return
        }
        let named = Set(settings.identityProviders.compactMap(AuthProvider.init(cognitoName:)))
        guard named.contains(.apple) else {
            self = .none
            return
        }
        self.init(providers: AuthProvider.allCases.filter(named.contains), hostedUI: settings)
    }

    private init(providers: [AuthProvider], hostedUI: CognitoHostedUISettings?) {
        self.providers = providers
        self.hostedUI = hostedUI
    }

    public func offers(_ provider: AuthProvider) -> Bool {
        providers.contains(provider)
    }
}

// MARK: - Agreement line (OD-20, NL-app-store-submission-09, V5-23)

/// The one Terms of Service and Code of Conduct agreement line, shown by Create
/// Account and under the Apple and Google buttons. One localizable markdown
/// string; both links resolve from ``ChapterFlowWebLinks``. Signing up or
/// signing in records nothing: the acceptance itself is recorded by the
/// first-run agreement in OnboardingFeature, which reads the server's status.
enum AuthAgreementCopy {
    static var text: AttributedString {
        ChapterFlowWebLinks.resolvingLegalLinks(in: AttributedString(localized: """
        By continuing, you agree to the [Terms of Service](terms) and the [Code of Conduct](conduct).
        """))
    }
}

#if os(iOS)
import DesignSystem
import SwiftUI

// MARK: - Provider buttons

/// The Apple and Google buttons, drawn only for the providers the gate offers.
/// With none offered it draws nothing, so the screen is the email-only screen.
///
/// The Apple button is drawn by the app rather than `SignInWithAppleButton`,
/// which always starts the native request and needs an entitlement this app
/// does not carry (OD-38). It follows Apple's button guidance: the Apple logo,
/// "Continue with Apple", label-on-background contrast in both appearances.
struct FederatedSignInButtons: View {
    let providers: [AuthProvider]
    let isLoading: Bool
    let signIn: (AuthProvider) -> Void

    var body: some View {
        if !providers.isEmpty {
            VStack(spacing: Space.sm) {
                ForEach(providers, id: \.self) { provider in
                    FederatedProviderButton(provider: provider) { signIn(provider) }
                        .disabled(isLoading)
                }
                // A first Apple or Google sign-in is a sign-up (V5-23).
                AuthAgreementLine()
            }
        }
    }
}

private struct FederatedProviderButton: View {
    let provider: AuthProvider
    let action: () -> Void

    private var title: LocalizedStringResource {
        switch provider {
        case .apple: "Continue with Apple"
        case .google: "Continue with Google"
        }
    }

    /// Apple's button is solid label-colored (black in light, white in dark);
    /// Google's is outlined, so the two never read as one control.
    private var isFilled: Bool { provider == .apple }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                if provider == .apple {
                    Image(systemName: "applelogo")
                        .accessibilityHidden(true)
                }
                Text(title)
                    .fontWeight(.semibold)
            }
            .foregroundStyle(isFilled ? Color.cfSurfacePrimary : Color.cfContentPrimary)
            .frame(maxWidth: .infinity, minHeight: Space.xxxl)
            .background(
                RoundedRectangle(cornerRadius: CFCornerRadius.control)
                    .fill(isFilled ? Color.cfContentPrimary : Color.cfSurfacePrimary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CFCornerRadius.control)
                    .strokeBorder(Color.cfContentPrimary, lineWidth: isFilled ? 0 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier("auth.federated.\(provider.rawValue)")
    }
}

/// ``AuthAgreementCopy`` as a footnote; its two links open the web pages.
struct AuthAgreementLine: View {
    var body: some View {
        Text(AuthAgreementCopy.text)
            .cfTextStyle(.footnote)
            .foregroundStyle(Color.cfContentSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

#Preview("Provider buttons") {
    FederatedSignInButtons(providers: AuthProvider.allCases, isLoading: false) { _ in }
        .padding(Space.xxl)
}
#endif // os(iOS)
