@preconcurrency import Amplify
import CoreKit
import Testing
@testable import AuthKit

/// FEDERATED (OD-12): what Amplify is told about the hosted UI. The OAuth block
/// is the only way Amplify can open it, so it exists exactly when a provider is
/// offered.
@Suite("Amplify configuration builder")
struct AmplifyConfigurationBuilderTests {
    @Test("Auth.Default.OAuth is present exactly when the hosted UI is configured")
    func oauthBlockPresentExactlyWhenConfigured() throws {
        let configured = AmplifyConfigurationBuilder.authPluginConfiguration(for: makeFederatedConfig())
        let oauth = try #require(configured.value(at: "Auth.Default.OAuth"))

        #expect(oauth.value(at: "WebDomain") == .string("auth.chapterflow.test"))
        #expect(oauth.value(at: "AppClientId") == .string("chapterflowclient1234567890"))
        #expect(oauth.value(at: "SignInRedirectURI") == .string("chapterflow://auth/callback"))
        #expect(oauth.value(at: "SignOutRedirectURI") == .string("chapterflow://auth/signout"))
        #expect(oauth.value(at: "Scopes") == .array([.string("openid"), .string("email"), .string("profile")]))
        // The user pool and SRP flow are unchanged.
        #expect(configured.value(at: "Auth.Default.authenticationFlowType") == .string("USER_SRP_AUTH"))
        #expect(configured.value(at: "CognitoUserPool.Default.AppClientId") == .string("chapterflowclient1234567890"))
    }

    @Test("an unconfigured or placeholder build gives Amplify no OAuth block", arguments: [
        makeAuthConfig(),
        makeFederatedConfig(domain: "auth.your-domain.auth.us-east-1.amazoncognito.com"),
        makeFederatedConfig(signOutRedirectURI: ""),
        makeFederatedConfig(providers: "Google"),
    ])
    func oauthBlockAbsentWhenNotConfigured(_ config: AppConfig) {
        let plugin = AmplifyConfigurationBuilder.authPluginConfiguration(for: config)

        #expect(plugin.value(at: "Auth.Default.OAuth") == nil)
        #expect(plugin.value(at: "Auth.Default.authenticationFlowType") == .string("USER_SRP_AUTH"))
        #expect(plugin.value(at: "CognitoUserPool.Default.PoolId") == .string(config.cognitoUserPoolID))
    }
}
