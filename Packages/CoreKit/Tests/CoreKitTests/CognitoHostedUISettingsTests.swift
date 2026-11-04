import Foundation
import Testing
@testable import CoreKit

/// The hosted-UI keys (OD-12, W5-SIGNIN-ACCOUNT FEDERATED): optional values
/// whose absence means "email-only", restored onto the validated value
/// production builds `AuthService` from.
@Suite("Cognito hosted-UI settings")
struct CognitoHostedUISettingsTests {
    private static let required: [String: String] = [
        AppConfig.InfoKey.apiBaseURL: "https://api.chapterflow.test",
        AppConfig.InfoKey.cognitoRegion: "us-east-1",
        AppConfig.InfoKey.cognitoUserPoolID: "us-east-1_ChapterFlowTest",
        AppConfig.InfoKey.cognitoClientID: "chapterflowclient1234567890",
        AppConfig.InfoKey.cognitoDomain: "auth.chapterflow.test",
    ]

    private static let federation: [String: String] = [
        AppConfig.InfoKey.cognitoFederatedProviders: "SignInWithApple, Google",
        AppConfig.InfoKey.cognitoSignInRedirectURI: "chapterflow://auth/callback",
        AppConfig.InfoKey.cognitoSignOutRedirectURI: "chapterflow://auth/signout",
        AppConfig.InfoKey.cognitoOAuthScopes: "openid email profile",
    ]

    private static func config(_ overrides: [String: String] = [:], dropping dropped: [String] = []) -> AppConfig {
        var values = required.merging(federation) { _, new in new }
        values.merge(overrides) { _, new in new }
        for key in dropped { values.removeValue(forKey: key) }
        return AppConfig.fromInfoValues(values)
    }

    @Test("absent keys read as not configured, never as a configuration failure")
    func absentKeysAreNotConfigured() {
        let config = AppConfig.fromInfoValues(Self.required)

        #expect(config.cognitoFederatedProviders.isEmpty)
        #expect(config.cognitoSignInRedirectURI.isEmpty)
        #expect(config.cognitoSignOutRedirectURI.isEmpty)
        #expect(config.cognitoOAuthScopes.isEmpty)
        #expect(config.cognitoHostedUI == nil)
        #expect(config.configurationIssues.isEmpty, "the optional keys never reach the setup screen")
    }

    @Test("a complete configuration yields the settings Amplify needs")
    func completeConfigurationIsRead() throws {
        let settings = try #require(Self.config().cognitoHostedUI)

        #expect(settings.domain == "auth.chapterflow.test")
        #expect(settings.appClientID == "chapterflowclient1234567890")
        #expect(settings.signInRedirectURI == "chapterflow://auth/callback")
        #expect(settings.signOutRedirectURI == "chapterflow://auth/signout")
        #expect(settings.scopes == ["openid", "email", "profile"])
        #expect(settings.identityProviders == ["SignInWithApple", "Google"])
    }

    /// `validate()` normalizes only the five required values (its file is
    /// outside this package's write roots, OWNER_DECISIONS O6.3), so the value
    /// production builds `AuthService` from has to get the hosted-UI keys back
    /// from the configuration it was validated from.
    @Test("the validated value production uses gets the hosted-UI keys back from its source")
    func validatedValueGetsTheKeysBack() throws {
        let config = Self.config()
        guard case .valid(let validated) = config.validate() else {
            Issue.record("expected a valid configuration")
            return
        }
        let restored = validated.value.carryingHostedUIKeys(from: config)
        #expect(restored == config)
        #expect(restored.cognitoHostedUI == config.cognitoHostedUI)
        #expect(restored.cognitoHostedUI != nil)
    }

    @Test("a value that carries hosted-UI keys keeps its own; a source without keys lends none")
    func carryingKeepsOwnKeys() {
        let own = Self.config([AppConfig.InfoKey.cognitoFederatedProviders: "SignInWithApple"])
        #expect(own.hasHostedUIKeys)
        #expect(own.carryingHostedUIKeys(from: Self.config()) == own)

        let bare = AppConfig.fromInfoValues(Self.required)
        #expect(!bare.hasHostedUIKeys)
        #expect(bare.carryingHostedUIKeys(from: bare) == bare)
        #expect(bare.carryingHostedUIKeys(from: bare).cognitoHostedUI == nil)
    }

    @Test("a value whose required values are not the source's gets none of its keys", arguments: [
        AppConfig.InfoKey.apiBaseURL,
        AppConfig.InfoKey.cognitoRegion,
        AppConfig.InfoKey.cognitoUserPoolID,
        AppConfig.InfoKey.cognitoClientID,
        AppConfig.InfoKey.cognitoDomain,
    ])
    func otherServicesGetNoKeys(_ key: String) {
        // The hermetic UI-test overlay's synthetic services are such a value.
        var values = Self.required
        values[key] = key == AppConfig.InfoKey.apiBaseURL ? "https://api.chapterflow.example" : "us-west-2-other"
        let other = AppConfig.fromInfoValues(values)
        #expect(other.carryingHostedUIKeys(from: Self.config()) == other)
        #expect(!other.carryingHostedUIKeys(from: Self.config()).hasHostedUIKeys)
    }

    @Test("surrounding whitespace in the source does not stop its keys coming back")
    func trimmedSourceStillMatches() throws {
        let padded = Self.config([AppConfig.InfoKey.cognitoDomain: "  auth.chapterflow.test\n"])
        guard case .valid(let validated) = padded.validate() else {
            Issue.record("expected a valid configuration")
            return
        }
        #expect(validated.value.carryingHostedUIKeys(from: padded).cognitoHostedUI != nil)
    }

    @Test("an incomplete or placeholder configuration is no configuration", arguments: [
        ("unexpanded provider list", [AppConfig.InfoKey.cognitoFederatedProviders: "$(COGNITO_FEDERATED_PROVIDERS)"]),
        ("empty provider list", [AppConfig.InfoKey.cognitoFederatedProviders: " "]),
        ("placeholder domain", [AppConfig.InfoKey.cognitoDomain: "auth.your-domain.auth.us-east-1.amazoncognito.com"]),
        ("X-filled client", [AppConfig.InfoKey.cognitoClientID: "XXXXXXXXXXXXXXXXXXXXXXXXXX"]),
        ("unexpanded callback", [AppConfig.InfoKey.cognitoSignInRedirectURI: "$(COGNITO_SIGN_IN_REDIRECT_URI)"]),
        ("callback outside the app's scheme", [AppConfig.InfoKey.cognitoSignInRedirectURI: "https://auth.chapterflow.test/cb"]),
        ("callback without a host", [AppConfig.InfoKey.cognitoSignOutRedirectURI: "chapterflow:"]),
        ("template callback", [AppConfig.InfoKey.cognitoSignOutRedirectURI: "chapterflow://<sign-out>"]),
        ("scopes without openid", [AppConfig.InfoKey.cognitoOAuthScopes: "email profile"]),
    ] as [(String, [String: String])])
    func incompleteConfigurationIsNotConfigured(_ label: String, _ overrides: [String: String]) {
        #expect(Self.config(overrides).cognitoHostedUI == nil, "\(label)")
    }

    @Test("a missing callback is no configuration", arguments: [
        AppConfig.InfoKey.cognitoSignInRedirectURI,
        AppConfig.InfoKey.cognitoSignOutRedirectURI,
        AppConfig.InfoKey.cognitoOAuthScopes,
        AppConfig.InfoKey.cognitoFederatedProviders,
        AppConfig.InfoKey.cognitoDomain,
    ])
    func missingKeyIsNotConfigured(_ key: String) {
        #expect(Self.config(dropping: [key]).cognitoHostedUI == nil)
    }

    @Test("the designated initializer stays source-compatible and email-only")
    func defaultedInitializerIsEmailOnly() {
        let config = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowTest",
            cognitoClientID: "chapterflowclient1234567890",
            cognitoDomain: "auth.chapterflow.test"
        )
        #expect(config.cognitoHostedUI == nil)
    }
}
