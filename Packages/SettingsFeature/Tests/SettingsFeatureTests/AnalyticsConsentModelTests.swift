import Testing
import Foundation
@testable import SettingsFeature
import AuthKit
import CoreKit
import Persistence

/// WP-PRIV-02 — the Settings-layer consent model API (CF-029).
///
/// No consent toggle screen is built here; these tests exercise the exposed
/// model API that a Privacy Settings toggle will bind to, proving default-OFF,
/// persistence, and account isolation (A grants → B default OFF).
@Suite("SettingsModel analytics consent")
struct AnalyticsConsentModelTests {

    private func makeContext(accountID: String) throws -> AccountContext {
        let identity = try #require(SessionIdentity(
            subject: accountID,
            username: "consent-reader",
            email: "consent-reader@example.test",
            source: .hermeticUITest
        ))
        let config = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowTests",
            cognitoClientID: "ChapterFlowConsentTests1234567890",
            cognitoDomain: "chapterflow-tests.auth.us-east-1.amazoncognito.com"
        )
        guard case let .valid(validated) = config.validate() else {
            throw ConsentTestError.invalidConfiguration
        }
        return AccountContext(identity: identity, config: validated)
    }

    private enum ConsentTestError: Error { case invalidConfiguration }

    @MainActor
    private func makeModel(
        context: AccountContext,
        store: any AnalyticsConsentStore
    ) -> SettingsModel {
        SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.consent.\(UUID().uuidString)")),
            onSignOut: {},
            accountContext: context,
            privacyService: PrivacySettingsService(namespace: context.storageNamespace, store: store)
        )
    }

    @Test("analytics consent defaults OFF")
    @MainActor
    func defaultsOff() throws {
        let store = UserDefaultsAnalyticsConsentStore(
            defaults: UserDefaults(suiteName: "test.consent.default.\(UUID().uuidString)")!
        )
        let model = makeModel(context: try makeContext(accountID: "consent-a"), store: store)
        #expect(model.analyticsConsentEnabled == false)
    }

    @Test("setting consent persists the account-scoped decision")
    @MainActor
    func setPersists() async throws {
        let store = UserDefaultsAnalyticsConsentStore(
            defaults: UserDefaults(suiteName: "test.consent.persist.\(UUID().uuidString)")!
        )
        let context = try makeContext(accountID: "consent-a")
        let model = makeModel(context: context, store: store)

        await model.setAnalyticsConsent(true)
        #expect(model.analyticsConsentEnabled == true)
        #expect(store.consent(forAccount: context.storageNamespace) == .granted)

        await model.setAnalyticsConsent(false)
        #expect(model.analyticsConsentEnabled == false)
        #expect(store.consent(forAccount: context.storageNamespace) == .denied)
    }

    @Test("account A grant does not leak to account B (default OFF after switch)")
    @MainActor
    func accountSwitchStartsOff() async throws {
        // One shared durable store, as the app would use across a sign-out/in.
        let store = UserDefaultsAnalyticsConsentStore(
            defaults: UserDefaults(suiteName: "test.consent.switch.\(UUID().uuidString)")!
        )

        let contextA = try makeContext(accountID: "consent-account-a")
        let modelA = makeModel(context: contextA, store: store)
        await modelA.setAnalyticsConsent(true)
        #expect(modelA.analyticsConsentEnabled == true)

        // Sign out A, sign in B: a fresh, B-scoped model reads B's own default.
        let contextB = try makeContext(accountID: "consent-account-b")
        let modelB = makeModel(context: contextB, store: store)
        #expect(modelB.analyticsConsentEnabled == false)
    }
}
