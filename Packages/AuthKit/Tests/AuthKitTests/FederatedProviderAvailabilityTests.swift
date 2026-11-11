import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// AuthKit's provider. Amplify, which several test files import, declares a
/// type of the same name; this file imports only AuthKit, so the alias is
/// unambiguous everywhere.
typealias ChapterFlowAuthProvider = AuthProvider

/// A configuration whose hosted UI is complete and real, naming `providers`
/// (Cognito names). Each override replaces one value.
func makeFederatedConfig(
    providers: String = "SignInWithApple Google",
    domain: String = "auth.chapterflow.test",
    signInRedirectURI: String = "chapterflow://auth/callback",
    signOutRedirectURI: String = "chapterflow://auth/signout",
    scopes: String = "openid email profile"
) -> AppConfig {
    AppConfig(
        apiBaseURL: "https://api.chapterflow.test",
        cognitoRegion: "us-east-1",
        cognitoUserPoolID: "us-east-1_ChapterFlowTest",
        cognitoClientID: "chapterflowclient1234567890",
        cognitoDomain: domain,
        cognitoFederatedProviders: providers,
        cognitoSignInRedirectURI: signInRedirectURI,
        cognitoSignOutRedirectURI: signOutRedirectURI,
        cognitoOAuthScopes: scopes
    )
}

/// FEDERATED invariant 6, OD-12, OD-38 (Guideline 4.8), NL-rebaseline-01.
@Suite("Federated provider availability")
@MainActor
struct FederatedProviderAvailabilityTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let label: String
        let config: AppConfig
        let expected: [AuthProvider]
        var testDescription: String { label }
    }

    nonisolated static let cases: [Case] = [
        Case(label: "nothing configured", config: makeAuthConfig(), expected: []),
        Case(
            label: "placeholder domain",
            config: makeFederatedConfig(domain: "auth.your-domain.auth.us-east-1.amazoncognito.com"),
            expected: []
        ),
        Case(label: "missing sign-in redirect URI", config: makeFederatedConfig(signInRedirectURI: ""), expected: []),
        Case(label: "missing sign-out redirect URI", config: makeFederatedConfig(signOutRedirectURI: ""), expected: []),
        Case(label: "scopes without openid", config: makeFederatedConfig(scopes: "email profile"), expected: []),
        Case(label: "Apple only", config: makeFederatedConfig(providers: "SignInWithApple"), expected: [.apple]),
        Case(label: "Google only (Guideline 4.8)", config: makeFederatedConfig(providers: "Google"), expected: []),
        Case(label: "both", config: makeFederatedConfig(), expected: [.apple, .google]),
        Case(label: "both, Google named first", config: makeFederatedConfig(providers: "Google,SignInWithApple"),
             expected: [.apple, .google]),
        Case(label: "unknown provider only", config: makeFederatedConfig(providers: "Facebook"), expected: []),
    ]

    @Test("providers are drawn only when configured, and never Google without Apple", arguments: cases)
    func providersDrawnOnlyWhenConfigured(_ testCase: Case) {
        let availability = FederatedSignInAvailability(config: testCase.config)

        #expect(availability.providers == testCase.expected)
        #expect((availability.hostedUI == nil) == testCase.expected.isEmpty)
        for provider in AuthProvider.allCases {
            #expect(availability.offers(provider) == testCase.expected.contains(provider))
        }
        // The screens read the same answer the session authority enforces.
        let service = AuthService(config: testCase.config, tokenStore: InMemoryTokenStore())
        #expect(service.federatedSignIn == availability)
    }

    @Test("the hermetic and example configurations are email-only")
    func shippedTemplatesAreEmailOnly() {
        let example = AppConfig(
            apiBaseURL: "https://api.chapterflow.example.com",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_XXXXXXXXX",
            cognitoClientID: "XXXXXXXXXXXXXXXXXXXXXXXXXX",
            cognitoDomain: "auth.your-domain.auth.us-east-1.amazoncognito.com",
            cognitoFederatedProviders: "SignInWithApple Google",
            cognitoSignInRedirectURI: "chapterflow://auth/callback",
            cognitoSignOutRedirectURI: "chapterflow://auth/signout",
            cognitoOAuthScopes: "openid email profile"
        )
        #expect(FederatedSignInAvailability(config: example).providers.isEmpty)
        #expect(FederatedSignInAvailability(config: .fromInfoValues([:])).providers.isEmpty)
    }

    /// OD-38, NL-rebaseline-01: Apple sign-in runs through the Cognito hosted
    /// UI, which needs no Sign in with Apple entitlement. Adding it without the
    /// owner's App ID registration breaks signing, so its absence is pinned.
    @Test("the Sign in with Apple entitlement stays absent")
    func appleSignInEntitlementStaysAbsent() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AuthKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AuthKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repository root
            .appendingPathComponent("Config/ChapterFlow.entitlements")
        let data = try Data(contentsOf: url)
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        // The file is the real one: it carries the entitlements the app ships.
        #expect(plist["com.apple.security.application-groups"] != nil)
        #expect(plist["com.apple.developer.applesignin"] == nil)
        #expect(try !#require(String(bytes: data, encoding: .utf8)).contains("applesignin"))
    }
}
