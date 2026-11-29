import Testing
import Foundation
@testable import CoreKit

/// WP-PRIV-02 — consent grant/revoke at the facade and the account-scoped
/// PrivacySettingsService (CF-029). Complements the default-off RED proof in
/// `AnalyticsConsentGateTests`.
@Suite("Analytics consent — grant, revoke, account scope")
struct AnalyticsConsentServiceTests {
    private let fixedNow: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
    private let accountA = "account-v1-\(String(repeating: "a", count: 64))"
    private let accountB = "account-v1-\(String(repeating: "b", count: 64))"

    @Test("granting consent lets optional events flow; the default stays denied")
    func grantEnablesCollection() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy, batchSize: 1, now: fixedNow)

        await client.record(.appOpen)        // denied by default → dropped
        #expect(await spy.isEmpty)

        await client.setConsent(.granted)
        await client.record(.appOpen)
        #expect(await spy.count == 1)
    }

    @Test("revoking consent discards queued events and drops new ones")
    func revokeDropsAndClears() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(
            transport: spy,
            consent: .granted,
            batchSize: 100,
            now: fixedNow
        )

        await client.record(.appOpen)
        #expect(await client.bufferedCount == 1)

        await client.setConsent(.denied)
        #expect(await client.bufferedCount == 0)   // buffered events discarded

        await client.record(.signIn(method: "cognito"))
        await client.flush()
        #expect(await spy.isEmpty)                 // new events dropped while denied
    }

    // MARK: - Account switch: A grants, sign out, B default OFF

    @Test("consent is account-scoped: A grants, B defaults denied")
    func consentIsAccountScoped() {
        let defaults = UserDefaults(suiteName: "ConsentScope-\(UUID().uuidString)")!
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults)

        #expect(store.consent(forAccount: accountA) == .denied)  // default OFF
        store.setConsent(.granted, forAccount: accountA)

        #expect(store.consent(forAccount: accountA) == .granted)
        #expect(store.consent(forAccount: accountB) == .denied)  // B never inherits A
    }

    @Test("a new account's service reads its own denied default after A granted")
    func accountSwitchStartsDenied() async {
        let defaults = UserDefaults(suiteName: "ConsentSwitch-\(UUID().uuidString)")!
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults)

        let serviceA = PrivacySettingsService(namespace: accountA, store: store)
        await serviceA.setAnalyticsConsent(.granted)
        #expect(serviceA.currentConsent == .granted)

        // Simulate sign out → account B signs in: a fresh, B-scoped service.
        let serviceB = PrivacySettingsService(namespace: accountB, store: store)
        #expect(serviceB.currentConsent == .denied)
        #expect(serviceB.isAnalyticsGranted == false)
    }

    @Test("PrivacySettingsService hydrates and applies persisted consent to the facade")
    func serviceHydratesAndApplies() async {
        let defaults = UserDefaults(suiteName: "ConsentService-\(UUID().uuidString)")!
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults)
        store.setConsent(.granted, forAccount: accountA)

        let applied = ConsentRecorder()
        let service = PrivacySettingsService(
            namespace: accountA,
            store: store,
            applyConsent: { consent in await applied.record(consent) }
        )

        await service.hydrate()                     // applied before any event
        #expect(await applied.last == .granted)
        #expect(service.currentConsent == .granted)

        await service.setAnalyticsConsent(.denied)
        #expect(await applied.last == .denied)
        #expect(store.consent(forAccount: accountA) == .denied)   // persisted
    }

    // MARK: - Pending opt-out (V4-08)

    @Test("a pending opt-out is persisted per account namespace and survives a new service")
    func pendingOptOutIsPersistedPerAccount() {
        let suite = "ConsentPending-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults)

        let serviceA = PrivacySettingsService(namespace: accountA, store: store)
        #expect(!serviceA.analyticsOptOutPending, "nothing is pending by default")
        serviceA.setAnalyticsOptOutPending(true)

        // A relaunch builds a new service over the same store.
        let relaunchedA = PrivacySettingsService(namespace: accountA, store: store)
        #expect(relaunchedA.analyticsOptOutPending)
        #expect(defaults.object(forKey: "com.chapterflow.privacy.analyticsOptOutPending.\(accountA)") != nil)
        // Account B never inherits A's pending opt-out.
        #expect(!PrivacySettingsService(namespace: accountB, store: store).analyticsOptOutPending)

        relaunchedA.setAnalyticsOptOutPending(false)
        #expect(!PrivacySettingsService(namespace: accountA, store: store).analyticsOptOutPending)
        #expect(defaults.object(forKey: "com.chapterflow.privacy.analyticsOptOutPending.\(accountA)") == nil,
                "a cleared opt-out leaves no key behind")
    }

    @Test("a stored value this build cannot read still counts as pending")
    func unreadablePendingValueStaysPending() {
        let suite = "ConsentPendingUnreadable-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("from-a-later-build", forKey: "com.chapterflow.privacy.analyticsOptOutPending.\(accountA)")
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults)
        #expect(store.isOptOutPending(forAccount: accountA), "unknown is not 'nothing pending'")
    }
}

/// Records the consent values a `PrivacySettingsService` pushes into the facade.
actor ConsentRecorder {
    private(set) var values: [AnalyticsConsent] = []
    func record(_ value: AnalyticsConsent) { values.append(value) }
    var last: AnalyticsConsent? { values.last }
}
