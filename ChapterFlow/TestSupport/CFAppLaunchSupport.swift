#if DEBUG
import AppFeature
import AuthKit
import CoreKit
import Foundation
import Persistence

/// Entry point for XCUITest environment overrides applied at app launch.
///
/// Called from ``ChapterFlowApp.init()`` before any SwiftUI scene is constructed.
/// Four env-var flags drive the hermetic infrastructure:
///
/// - `CF_STUB_SERVER=1` → registers ``CFStubURLProtocol`` so every URLSession
///   request in the app process is served by fixture-backed stubs.
/// - `CF_UITEST_BYPASS_AUTH=1` together with both hermetic flags → activates a
///   fixed in-memory synthetic session without reading or writing Keychain.
/// - `CF_HERMETIC_TEST_CONFIGURATION=1` together with `CF_STUB_SERVER=1` →
///   selects a typed, non-production API/Cognito configuration.
/// - `CF_INVALID_TEST_CONFIGURATION=1` → selects committed-equivalent
///   placeholders so the fail-closed root can be exercised independently of a
///   developer's ignored `Secrets.xcconfig`.
/// - `CF_UITEST_RESET_ACCOUNT_STATE=1` together with the hermetic bypass →
///   deletes the hermetic account's on-disk state before anything opens it.
///   **Declared testing seam** — see ``resetHermeticAccountStateIfRequested``.
///
/// All flags are harmless when absent; this file is stripped from release builds.
enum CFAppLaunchSupport {
    private static let hermeticConfigurationKey = "CF_HERMETIC_TEST_CONFIGURATION"
    private static let invalidConfigurationKey = "CF_INVALID_TEST_CONFIGURATION"
    private static let stubServerKey = "CF_STUB_SERVER"
    private static let suspendStorageKey = "CF_BOOTSTRAP_SUSPEND_STORAGE"
    private static let waitForProtectedDataKey = "CF_BOOTSTRAP_WAIT_PROTECTED_DATA"
    private static let failStorageOnceKey = "CF_BOOTSTRAP_FAIL_STORAGE_ONCE"
    private static let failSessionKey = "CF_BOOTSTRAP_FAIL_SESSION"
    private static let damagedStoreKey = "CF_BOOTSTRAP_DAMAGED_STORE"
    private static let damagedAccountStoreKey = "CF_SESSION_DAMAGED_ACCOUNT_STORE"
    private static let resetAccountStateKey = "CF_UITEST_RESET_ACCOUNT_STATE"
    private static let firstRunKey = "CF_UITEST_FIRST_RUN"

    static func applyUITestOverrides() {
        let env = ProcessInfo.processInfo.environment

        if env[stubServerKey] == "1" {
            // URLProtocol.registerClass adds CFStubURLProtocol to the shared
            // configuration, intercepting all requests on URLSession.shared and
            // any session created from the default configuration (including Amplify).
            URLProtocol.registerClass(CFStubURLProtocol.self)
            URLProtocol.registerClass(CFStubNotebookURLProtocol.self) // last registered is consulted first
        }

        resetHermeticAccountStateIfRequested(environment: env)
    }

    /// Deletes the hermetic account's durable state before anything opens it.
    ///
    /// **This is the one app-side testing seam WP-JOURNEY-01 declares**, and it
    /// exists because the simulator container is *not* reset between XCUITest
    /// cases: `CFUITestCase.setUp` only calls `app.launch()`, and the hermetic
    /// session resolves to one fixed storage namespace for every test in the
    /// lane. Two consequences, both of which make a green journey mean nothing:
    ///
    /// 1. **A durability assertion can be satisfied by a previous run.** The
    ///    exact-resume journey writes a note, kills the app and requires the
    ///    note back. Without a reset, the note the *last* run wrote is already
    ///    on disk, so the journey passes against an app that no longer persists
    ///    anything at all — the exact vacuity the package exists to remove.
    /// 2. **One journey's residue changes what another journey sees.** The
    ///    review outbox is account-wide, so grades a refusal journey left
    ///    queued are counted by the next journey's "nothing is still on this
    ///    device" reading. That makes isolation depend on class-name ordering
    ///    and on drain timing, which the WP rules out.
    ///
    /// The seam only removes state; it never fabricates any. It cannot report
    /// success the app did not earn, and it is off unless a test asks for it —
    /// so no existing test's behaviour changes. It is also gated on the full
    /// hermetic bypass, so a normal Debug launch can never delete real data.
    ///
    /// Runs before `resolveConfiguration`/`seedHermeticAccountPreferencesIfNeeded`
    /// and before the persistence stack is constructed, which is required: the
    /// store files must not be open when they are removed.
    static func resetHermeticAccountStateIfRequested(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults? = UserDefaults(suiteName: AppGroup.identifier),
        standardDefaults: UserDefaults = .standard
    ) {
        guard environment[resetAccountStateKey] == "1",
              environment[invalidConfigurationKey] != "1",
              SessionManager.isHermeticUITestBypass(environment: environment) else {
            return
        }

        // The account stores and the per-account download FileStore, keyed by
        // storage namespace under the same root `DefaultAccountPersistenceLoader`
        // uses. Removing the parent removes every namespace, so a test cannot be
        // poisoned by an account it does not know the name of.
        if let applicationSupport = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) {
            let accountsRoot = applicationSupport
                .appending(path: "com.chapterflow", directoryHint: .isDirectory)
                .appending(path: "accounts", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: accountsRoot)
        }

        // Account-scoped preferences live in the app-group defaults under an
        // `account.<namespace>.` prefix (see `seedHermeticAccountPreferencesIfNeeded`),
        // including the saved reading position an exact-resume journey asserts on.
        //
        // And in `.standard`, where `AIProcessingConsent` keeps the account's
        // `account.<namespace>.aiProcessingConsent.disclosureVersion` (V2-18):
        // without this a consent given in one journey was still granted in the
        // next, so the disclosure the Ask journey requires never appeared on a
        // reused simulator install.
        for key in standardDefaults.dictionaryRepresentation().keys where key.hasPrefix("account.") {
            standardDefaults.removeObject(forKey: key)
        }
        guard let defaults else { return }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("account.") {
            defaults.removeObject(forKey: key)
        }
    }

    /// Marks onboarding complete in the exact account-scoped store used by the
    /// fixed hermetic session. Configuration must be resolved and validated first
    /// so the derived storage namespace matches the real `SessionScope` graph.
    ///
    /// **`CF_UITEST_FIRST_RUN` opts out of the seeding.** This flag is what
    /// makes the first-run flow reachable from a UI test at all: without it
    /// every hermetic launch declares onboarding already complete, so the first
    /// thirty seconds of the product — the value sequence, the streak
    /// pre-prompt, the first shelf — is a stretch no lane in this target had
    /// ever walked (WP-ONB-03). It is gated on exactly the same hermetic bypass
    /// as the seeding it suppresses, so it cannot change a normal launch, and it
    /// only *withholds* a write — it never fabricates state, and the flow it
    /// exposes is the production one.
    @MainActor
    static func seedHermeticAccountPreferencesIfNeeded(
        config: AppConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults? = UserDefaults(suiteName: AppGroup.identifier)
    ) {
        guard environment[invalidConfigurationKey] != "1",
              environment[firstRunKey] != "1",
              SessionManager.isHermeticUITestBypass(environment: environment),
              case let .valid(validatedConfig) = config.validate() else {
            return
        }

        let context = SessionManager.hermeticUITestAccountContext(
            validatedConfig: validatedConfig
        )
        let preferences = AppPreferences(
            defaults: defaults,
            keyPrefix: "account.\(context.storageNamespace)."
        )
        preferences.onboardingCompleted = true
    }

    /// Returns a safe synthetic configuration only for the explicit hermetic
    /// XCUITest path. Requiring both flags prevents a normal Debug launch—or a
    /// smoke test using auth bypass alone—from activating it accidentally.
    static func resolveConfiguration(default defaultConfig: AppConfig) -> AppConfig {
        let env = ProcessInfo.processInfo.environment
        if env[invalidConfigurationKey] == "1" {
            // This fixture is intentionally minimal. Validation stops before
            // service construction, so Sentry and StoreKit identities remain
            // explicitly empty rather than inheriting developer configuration.
            return AppConfig(
                apiBaseURL: "https://api.chapterflow.example.com",
                cognitoRegion: "us-east-1",
                cognitoUserPoolID: "us-east-1_XXXXXXXXX",
                cognitoClientID: "XXXXXXXXXXXXXXXXXXXXXXXXXX",
                cognitoDomain: "auth.your-domain.auth.us-east-1.amazoncognito.com",
                sentryDSN: "",
                storeKitMonthlyProductID: "",
                storeKitAnnualProductID: "",
                storeKitAnnualUpfrontProductID: ""
            )
        }

        guard env[stubServerKey] == "1",
              env[hermeticConfigurationKey] == "1" else {
            return defaultConfig
        }

        let requiredServices = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowUITest",
            cognitoClientID: "chapterflowuitestclient12345",
            cognitoDomain: "auth.chapterflow.test"
        )
        return defaultConfig.applyingHermeticServiceOverlay(requiredServices)
    }

    /// Builds the production coordinator unless a bootstrap failure mode is
    /// explicitly requested inside the fully hermetic XCUITest boundary.
    static func makeBootstrap(
        config: AppConfig,
        buildConfiguration: AppBuildConfiguration
    ) -> AppBootstrapCoordinator {
        let env = ProcessInfo.processInfo.environment
        guard env[stubServerKey] == "1",
              env[hermeticConfigurationKey] == "1" else {
            return AppBootstrapCoordinator(
                config: config,
                buildConfiguration: buildConfiguration
            )
        }

        let mode: AppBootstrapDebugMode
        if env[suspendStorageKey] == "1" {
            mode = .suspendStorage
        } else if env[waitForProtectedDataKey] == "1" {
            mode = .waitForProtectedData
        } else if env[failStorageOnceKey] == "1" {
            mode = .failStorageOnce
        } else if env[failSessionKey] == "1" {
            mode = .failSessionConfiguration
        } else if env[damagedStoreKey] == "1" {
            // Storage keeps failing, Try Again included, until the consented reset.
            mode = .damagedStoreUntilReset
        } else if env[damagedAccountStoreKey] == "1" {
            // The account's store keeps failing until the account screen's reset.
            mode = .damagedAccountStoreUntilReset
        } else {
            mode = .live
        }

        return AppBootstrapCoordinator(
            config: config,
            buildConfiguration: buildConfiguration,
            debugMode: mode
        )
    }
}
#endif
