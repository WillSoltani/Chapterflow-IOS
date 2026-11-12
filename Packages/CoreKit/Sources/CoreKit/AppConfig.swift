import Foundation

/// Strongly-typed application configuration, populated from `Info.plist` keys
/// that are in turn injected from an `.xcconfig` file at build time.
///
/// The backing `Info.plist` values are wired up in the app target's build
/// settings (see `Secrets.xcconfig` / `Secrets.example.xcconfig`).
public struct AppConfig: Sendable, Equatable {
    public let apiBaseURL: String
    public let cognitoRegion: String
    public let cognitoUserPoolID: String
    public let cognitoClientID: String
    /// Custom Cognito domain, e.g. `auth.chapterflow.ca` (no https://, no trailing slash).
    public let cognitoDomain: String

    // MARK: - Cognito hosted UI (federated sign-in, OD-12)
    //
    // Optional, never required values: an absent or empty key means "not
    // configured", and the app is then email-only. ``cognitoHostedUI`` decides
    // whether the four together are a complete, real configuration.

    /// The identity providers the iOS app client offers, as Cognito names them
    /// (`SignInWithApple`, `Google`), separated by spaces or commas.
    public let cognitoFederatedProviders: String
    /// The hosted UI's sign-in callback, e.g. `chapterflow://auth/callback`.
    public let cognitoSignInRedirectURI: String
    /// The hosted UI's sign-out callback, e.g. `chapterflow://auth/signout`.
    public let cognitoSignOutRedirectURI: String
    /// The OAuth scopes the hosted UI requests, separated by spaces or commas.
    public let cognitoOAuthScopes: String
    /// Sentry DSN for crash reporting. An empty string disables Sentry entirely
    /// (the default in Debug builds and when the key is absent from Info.plist).
    public let sentryDSN: String

    // MARK: - StoreKit 2 product IDs

    /// App Store product ID for the monthly auto-renewable subscription.
    /// Set via `SK_MONTHLY_PRODUCT_ID` in the xcconfig / Secrets.xcconfig.
    public let storeKitMonthlyProductID: String
    /// App Store product ID for the annual auto-renewable subscription.
    /// Set via `SK_ANNUAL_PRODUCT_ID` in the xcconfig / Secrets.xcconfig.
    public let storeKitAnnualProductID: String
    /// App Store product ID for the optional annual-upfront (non-renewing) product.
    /// Leave empty in xcconfig to omit this tier from the paywall.
    public let storeKitAnnualUpfrontProductID: String

    /// Required fields absent from the source dictionary. Directly initialized
    /// empty strings remain distinguishable as explicitly present-but-empty.
    let missingRequiredFields: Set<AppConfigurationField>

    public init(
        apiBaseURL: String,
        cognitoRegion: String,
        cognitoUserPoolID: String,
        cognitoClientID: String,
        cognitoDomain: String = "",
        sentryDSN: String = "",
        storeKitMonthlyProductID: String = "",
        storeKitAnnualProductID: String = "",
        storeKitAnnualUpfrontProductID: String = "",
        cognitoFederatedProviders: String = "",
        cognitoSignInRedirectURI: String = "",
        cognitoSignOutRedirectURI: String = "",
        cognitoOAuthScopes: String = ""
    ) {
        self.apiBaseURL = apiBaseURL
        self.cognitoRegion = cognitoRegion
        self.cognitoUserPoolID = cognitoUserPoolID
        self.cognitoClientID = cognitoClientID
        self.cognitoDomain = cognitoDomain
        self.sentryDSN = sentryDSN
        self.storeKitMonthlyProductID = storeKitMonthlyProductID
        self.storeKitAnnualProductID = storeKitAnnualProductID
        self.storeKitAnnualUpfrontProductID = storeKitAnnualUpfrontProductID
        self.cognitoFederatedProviders = cognitoFederatedProviders
        self.cognitoSignInRedirectURI = cognitoSignInRedirectURI
        self.cognitoSignOutRedirectURI = cognitoSignOutRedirectURI
        self.cognitoOAuthScopes = cognitoOAuthScopes
        self.missingRequiredFields = []
    }

    /// Info.plist keys that carry the xcconfig-injected values.
    public enum InfoKey {
        public static let apiBaseURL = "APIBaseURL"
        public static let cognitoRegion = "CognitoRegion"
        public static let cognitoUserPoolID = "CognitoUserPoolID"
        public static let cognitoClientID = "CognitoClientID"
        public static let cognitoDomain = "CognitoDomain"
        /// Key injected from `SENTRY_DSN` xcconfig variable. Leave empty in
        /// Debug xcconfig to keep Sentry off during local development.
        public static let sentryDSN = "SentryDSN"
        public static let storeKitMonthlyProductID = "SKMonthlyProductID"
        public static let storeKitAnnualProductID = "SKAnnualProductID"
        public static let storeKitAnnualUpfrontProductID = "SKAnnualUpfrontProductID"
        /// Hosted-UI keys (OD-12). Not in `Config/Info.plist` yet: until
        /// W6-RELEASE-HYGIENE adds them, every build reads them as absent.
        public static let cognitoFederatedProviders = "CognitoFederatedProviders"
        public static let cognitoSignInRedirectURI = "CognitoSignInRedirectURI"
        public static let cognitoSignOutRedirectURI = "CognitoSignOutRedirectURI"
        public static let cognitoOAuthScopes = "CognitoOAuthScopes"
    }

    /// Reads configuration from the given bundle's Info.plist.
    ///
    /// Missing keys resolve to empty strings for source compatibility while
    /// retaining typed missing-field provenance for validation.
    public static func fromInfoPlist(_ bundle: Bundle = .main) -> AppConfig {
        fromInfoValues(bundle.infoDictionary ?? [:])
    }

    /// Dictionary-based parser used by the bundle loader and deterministic tests.
    public static func fromInfoValues(_ values: [String: Any]) -> AppConfig {
        let fields: [(AppConfigurationField, String)] = [
            (.apiBaseURL, InfoKey.apiBaseURL),
            (.cognitoRegion, InfoKey.cognitoRegion),
            (.cognitoUserPoolID, InfoKey.cognitoUserPoolID),
            (.cognitoClientID, InfoKey.cognitoClientID),
            (.cognitoDomain, InfoKey.cognitoDomain),
        ]
        let missing = Set(fields.compactMap { field, key in
            values[key] == nil ? field : nil
        })

        func value(_ key: String) -> String {
            values[key] as? String ?? ""
        }

        return AppConfig(
            apiBaseURL: value(InfoKey.apiBaseURL),
            cognitoRegion: value(InfoKey.cognitoRegion),
            cognitoUserPoolID: value(InfoKey.cognitoUserPoolID),
            cognitoClientID: value(InfoKey.cognitoClientID),
            cognitoDomain: value(InfoKey.cognitoDomain),
            sentryDSN: value(InfoKey.sentryDSN),
            storeKitMonthlyProductID: value(InfoKey.storeKitMonthlyProductID),
            storeKitAnnualProductID: value(InfoKey.storeKitAnnualProductID),
            storeKitAnnualUpfrontProductID: value(InfoKey.storeKitAnnualUpfrontProductID),
            cognitoFederatedProviders: value(InfoKey.cognitoFederatedProviders),
            cognitoSignInRedirectURI: value(InfoKey.cognitoSignInRedirectURI),
            cognitoSignOutRedirectURI: value(InfoKey.cognitoSignOutRedirectURI),
            cognitoOAuthScopes: value(InfoKey.cognitoOAuthScopes),
            missingRequiredFields: missing
        )
    }

    private init(
        apiBaseURL: String,
        cognitoRegion: String,
        cognitoUserPoolID: String,
        cognitoClientID: String,
        cognitoDomain: String,
        sentryDSN: String,
        storeKitMonthlyProductID: String,
        storeKitAnnualProductID: String,
        storeKitAnnualUpfrontProductID: String,
        cognitoFederatedProviders: String,
        cognitoSignInRedirectURI: String,
        cognitoSignOutRedirectURI: String,
        cognitoOAuthScopes: String,
        missingRequiredFields: Set<AppConfigurationField>
    ) {
        self.apiBaseURL = apiBaseURL
        self.cognitoRegion = cognitoRegion
        self.cognitoUserPoolID = cognitoUserPoolID
        self.cognitoClientID = cognitoClientID
        self.cognitoDomain = cognitoDomain
        self.sentryDSN = sentryDSN
        self.storeKitMonthlyProductID = storeKitMonthlyProductID
        self.storeKitAnnualProductID = storeKitAnnualProductID
        self.storeKitAnnualUpfrontProductID = storeKitAnnualUpfrontProductID
        self.cognitoFederatedProviders = cognitoFederatedProviders
        self.cognitoSignInRedirectURI = cognitoSignInRedirectURI
        self.cognitoSignOutRedirectURI = cognitoSignOutRedirectURI
        self.cognitoOAuthScopes = cognitoOAuthScopes
        self.missingRequiredFields = missingRequiredFields
    }
}

// MARK: - Cognito hosted UI

/// A complete, real Cognito hosted-UI configuration: what Amplify needs to run
/// `signInWithWebUI`, and the providers the app client offers.
///
/// Only ``AppConfig/cognitoHostedUI`` builds one, and only from values that are
/// all present and none a placeholder. Holds no secret: the app client has none.
public struct CognitoHostedUISettings: Sendable, Equatable {
    /// The hosted-UI domain, a bare host (`AppConfig.cognitoDomain`).
    public let domain: String
    public let appClientID: String
    public let signInRedirectURI: String
    public let signOutRedirectURI: String
    public let scopes: [String]
    /// Cognito's provider names, in configuration order, without duplicates.
    public let identityProviders: [String]
}

public extension AppConfig {
    /// The URL scheme the app owns (`CFBundleURLSchemes` in `Config/Info.plist`).
    /// Both hosted-UI callbacks must use it.
    static let hostedUICallbackScheme = "chapterflow"

    /// The hosted-UI configuration, or `nil` when it is absent, incomplete or a
    /// placeholder. `nil` means email-only, never an error.
    ///
    /// Complete means: the five required API and Cognito values validate (so the
    /// domain and app client are real), both callbacks are ``hostedUICallbackScheme``
    /// URLs with a host, the scopes include `openid`, and at least one provider
    /// is named.
    var cognitoHostedUI: CognitoHostedUISettings? {
        guard configurationIssues.isEmpty,
              let signIn = Self.hostedUICallback(cognitoSignInRedirectURI),
              let signOut = Self.hostedUICallback(cognitoSignOutRedirectURI) else {
            return nil
        }
        let scopes = Self.configuredList(cognitoOAuthScopes)
        let providers = Self.configuredList(cognitoFederatedProviders)
        guard scopes.contains("openid"), !providers.isEmpty else { return nil }
        return CognitoHostedUISettings(
            domain: ConfigurationValueInspection.trimmed(cognitoDomain),
            appClientID: ConfigurationValueInspection.trimmed(cognitoClientID),
            signInRedirectURI: signIn,
            signOutRedirectURI: signOut,
            scopes: scopes,
            identityProviders: providers
        )
    }

    /// Whether this value carries any hosted-UI key at all.
    var hasHostedUIKeys: Bool {
        ![cognitoFederatedProviders, cognitoSignInRedirectURI, cognitoSignOutRedirectURI, cognitoOAuthScopes]
            .allSatisfy { ConfigurationValueInspection.trimmed($0).isEmpty }
    }

    /// This value with the four hosted-UI keys taken from `source`, when this
    /// value carries none of its own and its five required values are
    /// `source`'s (trimmed); otherwise this value unchanged.
    ///
    /// `validate()` normalizes only the five required values, so the validated
    /// value production builds `AuthService` from carries no hosted-UI key.
    /// AuthKit restores them from the configuration they were read from (the
    /// bundle's Info.plist). A value that is not that configuration's own, such
    /// as the hermetic UI-test overlay's synthetic services, gets nothing, so a
    /// hermetic launch stays email-only whatever the build carries.
    /// ``cognitoHostedUI`` then decides, as for any value, whether the keys are
    /// a complete, real configuration.
    func carryingHostedUIKeys(from source: AppConfig) -> AppConfig {
        guard !hasHostedUIKeys, hasRequiredValues(of: source) else { return self }
        return AppConfig(
            apiBaseURL: apiBaseURL,
            cognitoRegion: cognitoRegion,
            cognitoUserPoolID: cognitoUserPoolID,
            cognitoClientID: cognitoClientID,
            cognitoDomain: cognitoDomain,
            sentryDSN: sentryDSN,
            storeKitMonthlyProductID: storeKitMonthlyProductID,
            storeKitAnnualProductID: storeKitAnnualProductID,
            storeKitAnnualUpfrontProductID: storeKitAnnualUpfrontProductID,
            cognitoFederatedProviders: source.cognitoFederatedProviders,
            cognitoSignInRedirectURI: source.cognitoSignInRedirectURI,
            cognitoSignOutRedirectURI: source.cognitoSignOutRedirectURI,
            cognitoOAuthScopes: source.cognitoOAuthScopes,
            missingRequiredFields: missingRequiredFields
        )
    }

    private func hasRequiredValues(of source: AppConfig) -> Bool {
        let trim = ConfigurationValueInspection.trimmed
        return trim(apiBaseURL) == trim(source.apiBaseURL)
            && trim(cognitoRegion) == trim(source.cognitoRegion)
            && trim(cognitoUserPoolID) == trim(source.cognitoUserPoolID)
            && trim(cognitoClientID) == trim(source.cognitoClientID)
            && trim(cognitoDomain) == trim(source.cognitoDomain)
    }

    private static func hostedUICallback(_ raw: String) -> String? {
        let value = ConfigurationValueInspection.trimmed(raw)
        guard isRealValue(value),
              let components = URLComponents(string: value),
              components.scheme?.lowercased() == hostedUICallbackScheme,
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            return nil
        }
        return value
    }

    /// Splits a space- or comma-separated value, dropping empties and repeats.
    /// A placeholder list is no list.
    private static func configuredList(_ raw: String) -> [String] {
        guard isRealValue(ConfigurationValueInspection.trimmed(raw)) else { return [] }
        var seen = Set<String>()
        return raw
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map(String.init)
            .filter { seen.insert($0).inserted }
    }

    /// Present, expanded, and not a template or X-filled placeholder.
    private static func isRealValue(_ value: String) -> Bool {
        // The field only labels the issue; the detection is the same for all.
        ConfigurationValueInspection.preliminaryIssue(for: value, field: .cognitoDomain, isMissing: false) == nil
    }
}
