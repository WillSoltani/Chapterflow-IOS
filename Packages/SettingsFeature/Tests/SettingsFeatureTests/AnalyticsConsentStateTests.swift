import Testing
import Foundation
@testable import SettingsFeature
import AuthKit
import CoreKit
import Networking
import Persistence

// The second half of the OD-15 consent loop's pins: what Settings shows while a
// change is in flight and after it fails, the model half of the post-onboarding
// prompt, and the V2-13 withdraw row. The harness (`ConsentHarness`,
// `GatedSettingsClient`, the deployed fixtures) is in `AnalyticsConsentLoopTests.swift`.

// MARK: - What Settings shows during and after a change (invariants 2-4)

@Suite("Analytics consent — what Settings shows")
struct AnalyticsConsentPresentationTests {

    @Test("while the opt-in is in flight the confirmed value is unchanged and the change is pending")
    @MainActor
    func theToggleNeverShowsTheTargetWhileInFlight() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        let client = GatedSettingsClient(echo: true)
        let model = harness.model(client: client)

        let optIn = Task { await model.setAnalyticsConsent(true) }
        #expect(await eventually { await client.patchIsHeld })
        #expect(model.analyticsConsentPendingTarget == true)
        #expect(model.analyticsParticipationConfirmed == false, "the toggle must not show the target value")
        #expect(!model.analyticsConsentEnabled)

        await client.release()
        await optIn.value
        #expect(model.analyticsConsentPendingTarget == nil)
        #expect(model.analyticsParticipationConfirmed)
        #expect(model.analyticsConsentIssue == nil)
    }

    @Test("a failed opt-in shows a retryable error, and Try Again re-sends true")
    @MainActor
    func aFailedOptInIsRetryable() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        let repo = FakeSettingsRepository()
        repo.analyticsPatchEcho = .absent
        let model = SettingsModel(
            repository: repo,
            preferences: AppPreferences(defaults: harness.defaults),
            onSignOut: {},
            accountContext: harness.context,
            privacyService: harness.privacyService()
        )

        await model.setAnalyticsConsent(true)
        #expect(model.analyticsConsentIssue == .optInNotConfirmed)
        #expect(!model.analyticsParticipationConfirmed)
        #expect(!model.analyticsConsentEnabled)

        repo.analyticsPatchEcho = nil
        await model.retryAnalyticsConsent()
        #expect(repo.patchedAnalyticsParticipation == [true, true])
        #expect(model.analyticsConsentIssue == nil)
        #expect(model.analyticsParticipationConfirmed)
        #expect(model.analyticsConsentEnabled)
    }

    @Test("a failed opt-out keeps the device off, keeps the account's value on screen, and says so")
    @MainActor
    func aFailedOptOutIsNeverSuccess() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        harness.store.setConsent(.granted, forAccount: harness.context.storageNamespace)
        let repo = FakeSettingsRepository()
        repo.shouldFail = true
        let model = SettingsModel(
            repository: repo,
            preferences: AppPreferences(defaults: harness.defaults),
            onSignOut: {},
            accountContext: harness.context,
            privacyService: harness.privacyService()
        )
        #expect(model.analyticsParticipationConfirmed)

        await model.setAnalyticsConsent(false)

        #expect(model.analyticsConsentIssue == .optOutNotSaved)
        #expect(!model.analyticsConsentEnabled, "the device must have stopped collecting")
        #expect(model.analyticsParticipationConfirmed, "the account still says on; never shown as saved")
        #expect(await harness.facade.applied == [.denied])

        // A later read that still says `true` does not silently turn the device back on.
        repo.shouldFail = false
        repo.stubbedAnalyticsParticipation = .recorded(true)
        await model.load()
        #expect(!model.analyticsConsentEnabled)
        #expect(model.analyticsConsentIssue == .optOutNotSaved)

        await model.retryAnalyticsConsent()
        #expect(repo.patchedAnalyticsParticipation == [false])
        #expect(model.analyticsConsentIssue == nil)
        #expect(!model.analyticsParticipationConfirmed)
    }

    @Test("an unreadable server value changes nothing")
    @MainActor
    func anUnreadableServerValueChangesNothing() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        harness.store.setConsent(.granted, forAccount: harness.context.storageNamespace)
        let client = MockAPIClient()
        await client.setStub(
            .success(Data(#"{"settings":{"privacy":{"analyticsParticipation":"yes"}},"updatedAt":null}"#.utf8)),
            for: "/book/me/settings"
        )
        let model = harness.model(client: client)

        await model.load()
        #expect(model.analyticsConsentEnabled)
        #expect(await harness.facade.applied.isEmpty)
    }
}

// MARK: - The post-onboarding prompt's model half (invariant 6)

@Suite("Analytics consent — prompt support")
struct AnalyticsConsentPromptSupportTests {

    @Test("Not now records 'asked' under the account's existing consent key, and sends nothing")
    @MainActor
    func notNowRecordsAskedUnderTheSameKey() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        let repo = FakeSettingsRepository()
        let model = SettingsModel(
            repository: repo,
            preferences: AppPreferences(defaults: harness.defaults),
            onSignOut: {},
            accountContext: harness.context,
            privacyService: harness.privacyService()
        )
        #expect(!model.analyticsConsentDecisionRecorded)

        await model.recordAnalyticsConsentAsked()

        #expect(model.analyticsConsentDecisionRecorded)
        #expect(harness.defaults.string(forKey: harness.consentKey) == AnalyticsConsent.denied.rawValue)
        // The account-erasure sweep finds it: the key is the one it removes.
        #expect(harness.consentKey == AccountErasureRegistry.analyticsConsentKey(namespace: harness.context.storageNamespace))
        #expect(repo.patchedAnalyticsParticipation.isEmpty)
        #expect(!model.analyticsConsentEnabled)
    }

    @Test("Not now never overwrites a decision that already exists")
    @MainActor
    func notNowNeverOverwritesADecision() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        harness.store.setConsent(.granted, forAccount: harness.context.storageNamespace)
        let model = SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: harness.defaults),
            onSignOut: {},
            accountContext: harness.context,
            privacyService: harness.privacyService()
        )
        await model.recordAnalyticsConsentAsked()
        #expect(harness.store.consent(forAccount: harness.context.storageNamespace) == .granted)
        #expect(await harness.facade.applied.isEmpty)
    }

    @Test("the prompt's server read is nil when it fails, and the server value when it succeeds")
    @MainActor
    func thePromptReadIsUnknownOnFailure() async throws {
        let harness = try ConsentHarness()
        defer { harness.tearDown() }
        let repo = FakeSettingsRepository()
        let model = SettingsModel(
            repository: repo,
            preferences: AppPreferences(defaults: harness.defaults),
            onSignOut: {},
            accountContext: harness.context,
            privacyService: harness.privacyService()
        )
        repo.shouldFail = true
        #expect(await model.readServerAnalyticsParticipation() == nil)
        #expect(!model.analyticsConsentDecisionRecorded)

        repo.shouldFail = false
        #expect(await model.readServerAnalyticsParticipation() == .absent)
        #expect(!model.analyticsConsentDecisionRecorded, "absent never invents a decision")

        repo.stubbedAnalyticsParticipation = .recorded(true)
        #expect(await model.readServerAnalyticsParticipation() == .recorded(true))
        #expect(model.analyticsConsentEnabled)
    }
}

// MARK: - V2-13 through Settings

@Suite("AI processing consent — the Settings row")
struct AIProcessingConsentSettingsRowTests {

    @Test("the withdraw row is offered only while consent is granted, and withdrawing re-gates Ask")
    @MainActor
    func withdrawFromSettingsReGatesAsk() async throws {
        let harness = try ConsentHarness(accountID: "ai-withdraw-row")
        defer { harness.tearDown() }
        let consent = AIProcessingConsent(suiteName: harness.suiteName)
        let namespace = harness.context.storageNamespace

        let before = SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: harness.defaults),
            onSignOut: {},
            accountContext: harness.context,
            aiProcessingConsent: consent
        )
        #expect(!before.aiProcessingConsentGranted, "nothing to withdraw before the first agreement")

        consent.grant(forAccount: namespace)
        await before.load()
        #expect(before.aiProcessingConsentGranted, "Settings reads the agreement Ask recorded")

        before.withdrawAIProcessingConsent()

        #expect(!before.aiProcessingConsentGranted)
        #expect(before.aiProcessingConsentWithdrawn)
        #expect(!consent.isGranted(forAccount: namespace), "Ask must show its disclosure again")
        #expect(
            harness.defaults.object(forKey: AIProcessingConsentWithdrawTests.aiConsentKey(namespace)) as? Int == 0,
            "the key stays, holding a non-granting value, under the account-erasure prefix"
        )
        #expect(AIProcessingConsentWithdrawTests.aiConsentKey(namespace).hasPrefix("account.\(namespace)."))
    }
}
