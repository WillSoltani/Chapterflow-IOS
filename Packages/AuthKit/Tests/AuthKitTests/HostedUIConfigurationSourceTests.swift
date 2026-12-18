@preconcurrency import Amplify
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// FEDERATED (OD-12): the hosted-UI keys reach the production service.
///
/// The composition root builds `AuthService` from the validated value, and
/// `validate()` normalizes only the five required values, so that value carries
/// no hosted-UI key. The service restores them from the configuration they were
/// read from (the bundle's Info.plist); without that, a build whose Info.plist
/// configures Apple and Google would still be email-only.
@Suite("Hosted-UI keys reach the production service")
@MainActor
struct HostedUIConfigurationSourceTests {
    private static let required: [String: String] = [
        AppConfig.InfoKey.apiBaseURL: "https://api.chapterflow.test",
        AppConfig.InfoKey.cognitoRegion: "us-east-1",
        AppConfig.InfoKey.cognitoUserPoolID: "us-east-1_ChapterFlowTest",
        AppConfig.InfoKey.cognitoClientID: "chapterflowclient1234567890",
        AppConfig.InfoKey.cognitoDomain: "auth.chapterflow.test",
    ]

    private static let federation: [String: String] = [
        AppConfig.InfoKey.cognitoFederatedProviders: "SignInWithApple Google",
        AppConfig.InfoKey.cognitoSignInRedirectURI: "chapterflow://auth/callback",
        AppConfig.InfoKey.cognitoSignOutRedirectURI: "chapterflow://auth/signout",
        AppConfig.InfoKey.cognitoOAuthScopes: "openid email profile",
    ]

    /// The value `ConfiguredAppRootView` hands `AuthService(config:)`.
    private func productionValue(of source: AppConfig) throws -> AppConfig {
        guard case .valid(let validated) = source.validate() else {
            throw ConfigurationInvalid()
        }
        return validated.value
    }

    private struct ConfigurationInvalid: Error {}

    private func makeService(config: AppConfig, hostedUISource: AppConfig?) -> AuthService {
        AuthService(
            config: config,
            tokenStore: InMemoryTokenStore(),
            sessionClient: ScriptedCognitoSessionClient(
                session: .init(isSignedIn: false, tokens: nil),
                user: .init(userId: subjectA, username: "reader", email: nil)
            ),
            hostedUISource: hostedUISource
        )
    }

    @Test("the validated value still offers the providers its Info.plist configures, and Amplify gets the hosted UI")
    func validatedValueOffersConfiguredProviders() throws {
        let source = AppConfig.fromInfoValues(Self.required.merging(Self.federation) { _, new in new })
        let service = makeService(config: try productionValue(of: source), hostedUISource: source)

        #expect(service.federatedSignIn.providers == [.apple, .google])
        #expect(service.federatedSignIn == FederatedSignInAvailability(config: source))
        let plugin = AmplifyConfigurationBuilder.authPluginConfiguration(for: service.config)
        let oauth = try #require(plugin.value(at: "Auth.Default.OAuth"), "Amplify must be able to open the hosted UI")
        #expect(oauth.value(at: "WebDomain") == .string("auth.chapterflow.test"))
        #expect(oauth.value(at: "SignInRedirectURI") == .string("chapterflow://auth/callback"))
    }

    @Test("an Info.plist without the keys leaves the validated value email-only")
    func absentKeysStayEmailOnly() throws {
        let source = AppConfig.fromInfoValues(Self.required)
        let service = makeService(config: try productionValue(of: source), hostedUISource: source)

        #expect(service.federatedSignIn == .none)
        let plugin = AmplifyConfigurationBuilder.authPluginConfiguration(for: service.config)
        #expect(plugin.value(at: "Auth.Default.OAuth") == nil)
    }

    @Test("a value that is not the source's own, like the hermetic overlay's, stays email-only")
    func otherServicesStayEmailOnly() throws {
        // The hermetic UI-test overlay copies only five synthetic required
        // values; the build's Info.plist keys never reach it.
        let bundle = AppConfig.fromInfoValues(Self.required.merging(Self.federation) { _, new in new })
        let hermetic = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowUITest",
            cognitoClientID: "chapterflowuitestclient12345",
            cognitoDomain: "auth.chapterflow.test"
        )
        let service = makeService(config: try productionValue(of: hermetic), hostedUISource: bundle)

        #expect(service.federatedSignIn == .none)
        #expect(service.config == hermetic)
        let plugin = AmplifyConfigurationBuilder.authPluginConfiguration(for: service.config)
        #expect(plugin.value(at: "Auth.Default.OAuth") == nil)
    }

    @Test("a value that carries its own hosted-UI keys keeps them")
    func ownKeysWin() throws {
        let appleOnly = makeFederatedConfig(providers: "SignInWithApple")
        let service = makeService(config: appleOnly, hostedUISource: makeFederatedConfig())

        #expect(service.federatedSignIn.providers == [.apple])
        #expect(service.config == appleOnly)
    }

    /// The production initializer is the only path the composition root uses,
    /// and a test process's main bundle carries no Cognito key, so what it
    /// reads is pinned as written.
    @Test("the production initializer reads the keys from the main bundle's Info.plist")
    func productionInitializerReadsTheMainBundle() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Sources/AuthKit/AuthService.swift"),
            encoding: .utf8
        )
        #expect(source.contains("hostedUISource: AppConfig.fromInfoPlist(.main)"))
        #expect(source.contains("let effective = hostedUISource.map(config.carryingHostedUIKeys(from:)) ?? config"))
        #expect(source.contains("self.federatedSignIn = FederatedSignInAvailability(config: effective)"))
    }
}
