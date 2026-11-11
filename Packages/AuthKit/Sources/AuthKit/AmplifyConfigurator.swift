@preconcurrency import Amplify
@preconcurrency import AWSPluginsCore
import AWSCognitoAuthPlugin
import CoreKit

/// One-time Amplify configuration. Calling `configure` after the first
/// successful call is a no-op, making it safe to call from tests.
@MainActor
enum AmplifyConfigurator {
    private static var configured = false

    static func configure(with config: AppConfig) throws {
        guard !configured else { return }

        let authConfig = AuthCategoryConfiguration(
            plugins: ["awsCognitoAuthPlugin": AmplifyConfigurationBuilder.authPluginConfiguration(for: config)]
        )
        let amplifyConfig = AmplifyConfiguration(auth: authConfig)

        try Amplify.add(plugin: AWSCognitoAuthPlugin())
        try Amplify.configure(amplifyConfig)
        configured = true
    }
}

/// The Cognito plugin configuration, built purely from `AppConfig` so tests can
/// read exactly what Amplify is given.
enum AmplifyConfigurationBuilder {
    /// The plugin JSON. `Auth.Default.OAuth` (the hosted UI) is present exactly
    /// when ``FederatedSignInAvailability`` offers a provider, so an email-only
    /// build hands Amplify no hosted-UI configuration at all.
    static func authPluginConfiguration(for config: AppConfig) -> JSONValue {
        var authDefault: [String: JSONValue] = [
            "authenticationFlowType": .string("USER_SRP_AUTH"),
        ]
        if let hostedUI = FederatedSignInAvailability(config: config).hostedUI {
            // Keys and shape read by amplify-swift 2.58.4,
            // `ConfigurationHelper.parseHostedConfiguration(configuration:)`.
            authDefault["OAuth"] = .object([
                "WebDomain": .string(hostedUI.domain),
                "AppClientId": .string(hostedUI.appClientID),
                "SignInRedirectURI": .string(hostedUI.signInRedirectURI),
                "SignOutRedirectURI": .string(hostedUI.signOutRedirectURI),
                "Scopes": .array(hostedUI.scopes.map(JSONValue.string)),
            ])
        }
        return .object([
            "UserAgent": .string("aws-amplify/cli"),
            "Version": .string("0.1.0"),
            "IdentityManager": .object(["Default": .object([:])]),
            "CognitoUserPool": .object([
                "Default": .object([
                    "PoolId": .string(config.cognitoUserPoolID),
                    "AppClientId": .string(config.cognitoClientID),
                    "Region": .string(config.cognitoRegion),
                ]),
            ]),
            "Auth": .object(["Default": .object(authDefault)]),
        ])
    }
}
