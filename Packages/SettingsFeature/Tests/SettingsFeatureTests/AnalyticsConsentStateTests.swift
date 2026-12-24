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

    /// One agreement covers three features, so taking it back is about all three.
    @Test("the withdrawal texts name everything the agreement covers")
    func withdrawalTextsNameEveryFeature() {
        for text in [SettingsView.aiConsentWithdrawnMessage, SettingsView.aiConsentWithdrawHint] {
            for feature in ["Ask the Book", "reflection feedback", "scenarios"] {
                #expect(text.contains(feature), "\(text) leaves out \(feature)")
            }
            #expect(text.contains("consent"))
        }
    }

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

// MARK: - V4-08: unknown is not Off, and an unsaved opt-out survives a relaunch

@Suite("Analytics consent — unknown state and pending opt-out (V4-08)")
struct AnalyticsConsentStateTests {

    @MainActor
    private func model(_ harness: ConsentHarness, _ repo: FakeSettingsRepository) -> SettingsModel {
        SettingsModel(
            repository: repo,
            preferences: AppPreferences(defaults: harness.defaults),
            onSignOut: {},
            accountContext: harness.context,
            privacyService: harness.privacyService()
        )
    }

    /// What the row says, the way the row computes it.
    @MainActor
    private func rendered(_ model: SettingsModel) -> String {
        SettingsView.analyticsConsentAccessibilityValue(
            confirmed: model.analyticsParticipationConfirmed,
            known: model.analyticsParticipationKnown,
            pending: model.analyticsConsentPendingTarget != nil
        )
    }

    @Test("before a server value is known the row is neither Off nor On, and says it is unknown")
    @MainActor
    func unknownServerStateIsNotRenderedOff() async throws {
        let off = String(localized: "Off")
        let on = String(localized: "On")
        let unknown = SettingsView.analyticsConsentUnknownValue
        #expect(unknown != off && unknown != on)

        // A new device for this account, whose server read failed.
        let fresh = try ConsentHarness(accountID: "v4-08-new-device")
        defer { fresh.tearDown() }
        let failing = FakeSettingsRepository()
        failing.shouldFail = true
        let newDevice = model(fresh, failing)
        #expect(!newDevice.analyticsParticipationKnown, "nothing has been read yet")
        #expect(rendered(newDevice) == unknown)
        await newDevice.load()
        #expect(!newDevice.analyticsParticipationKnown)
        #expect(rendered(newDevice) == unknown, "a failed read must not render Off")

        // A device holding this account's earlier (server-confirmed) grant, whose
        // read failed: the local decision is not a server value either.
        let granted = try ConsentHarness(accountID: "v4-08-granted-device")
        defer { granted.tearDown() }
        granted.store.setConsent(.granted, forAccount: granted.context.storageNamespace)
        let grantedDevice = model(granted, failing)
        await grantedDevice.load()
        #expect(rendered(grantedDevice) == unknown, "the local decision must not render On")
        #expect(grantedDevice.analyticsConsentEnabled, "unknown changes nothing the device does")

        // An unreadable server value stays unknown; a readable one is shown.
        let unreadable = try ConsentHarness(accountID: "v4-08-unreadable")
        defer { unreadable.tearDown() }
        let client = MockAPIClient()
        await client.setStub(
            .success(Data(#"{"settings":{"privacy":{"analyticsParticipation":"yes"}},"updatedAt":null}"#.utf8)),
            for: "/book/me/settings"
        )
        let unreadableModel = unreadable.model(client: client)
        await unreadableModel.load()
        #expect(rendered(unreadableModel) == unknown, "unreadable is unknown, not Off")

        let readable = FakeSettingsRepository()
        readable.stubbedAnalyticsParticipation = .absent
        let readableModel = model(fresh, readable)
        await readableModel.load()
        #expect(readableModel.analyticsParticipationKnown)
        #expect(rendered(readableModel) == off, "the server said not opted in")

        readable.stubbedAnalyticsParticipation = .recorded(true)
        await readableModel.load()
        #expect(rendered(readableModel) == on)
    }

    @Test("an unconfirmed opt-out survives a relaunch, a server true does not re-grant, and load retries false until echoed")
    @MainActor
    func pendingOptOutSurvivesRelaunchAndRetries() async throws {
        let harness = try ConsentHarness(accountID: "v4-08-pending-opt-out")
        defer { harness.tearDown() }
        let namespace = harness.context.storageNamespace
        let pendingKey = AccountErasureRegistry.analyticsOptOutPendingKey(namespace: namespace)
        harness.store.setConsent(.granted, forAccount: namespace)
        let repo = FakeSettingsRepository()
        // A second model of this account, built before the opt-out: no issue of its own.
        let earlier = model(harness, repo)

        // The opt-out's PATCH fails: the device stops, the account still says on.
        repo.shouldFail = true
        let first = model(harness, repo)
        await first.setAnalyticsConsent(false)
        #expect(first.analyticsConsentIssue == .optOutNotSaved)
        #expect(!first.analyticsConsentEnabled)
        #expect(harness.defaults.object(forKey: pendingKey) != nil, "the pending opt-out is on disk, under the erased key")
        // The persisted record alone keeps a server true from re-granting.
        repo.shouldFail = false
        repo.stubbedAnalyticsParticipation = .recorded(true)
        await earlier.load()
        #expect(!earlier.analyticsConsentEnabled, "a model without the issue re-granted over the pending opt-out")
        #expect(earlier.analyticsConsentIssue == .optOutNotSaved)

        // Relaunch 1: the server reads true, and the retried PATCH is still not echoed.
        repo.shouldFail = false
        repo.stubbedAnalyticsParticipation = .recorded(true)
        repo.analyticsPatchEcho = .absent
        let relaunched = model(harness, repo)
        #expect(relaunched.analyticsConsentIssue == .optOutNotSaved, "the issue is shown again after the relaunch")
        #expect(!relaunched.analyticsConsentEnabled)
        await relaunched.load()
        #expect(!relaunched.analyticsConsentEnabled, "a server true must not re-grant after an unsaved opt-out")
        #expect(!(await harness.facade.applied.contains(.granted)), "the facade was never granted")
        #expect(repo.patchedAnalyticsParticipation == [false], "the next load re-sends false")
        #expect(relaunched.analyticsConsentIssue == .optOutNotSaved)
        #expect(relaunched.analyticsParticipationKnown)
        #expect(relaunched.analyticsParticipationConfirmed, "the account still says on, and the row says so")
        #expect(harness.defaults.object(forKey: pendingKey) != nil, "not echoed: still pending")

        // Relaunch 2: the retry is echoed. The opt-out is saved and no longer pending.
        repo.stubbedAnalyticsParticipation = .recorded(true)
        repo.analyticsPatchEcho = nil
        let echoed = model(harness, repo)
        await echoed.load()
        #expect(repo.patchedAnalyticsParticipation == [false, false])
        #expect(echoed.analyticsConsentIssue == nil)
        #expect(!echoed.analyticsParticipationConfirmed)
        #expect(!echoed.analyticsConsentEnabled)
        #expect(harness.defaults.object(forKey: pendingKey) == nil)

        // Relaunch 3: nothing is pending, so nothing is re-sent.
        let settled = model(harness, repo)
        #expect(settled.analyticsConsentIssue == nil)
        await settled.load()
        #expect(repo.patchedAnalyticsParticipation == [false, false])
    }

    @Test("a pending opt-out is withdrawn by turning analytics back on, and cleared by a server false")
    @MainActor
    func pendingOptOutClearsOnlyOnTheAccountsAnswer() async throws {
        let harness = try ConsentHarness(accountID: "v4-08-pending-clears")
        defer { harness.tearDown() }
        let pendingKey = AccountErasureRegistry.analyticsOptOutPendingKey(namespace: harness.context.storageNamespace)
        harness.store.setConsent(.granted, forAccount: harness.context.storageNamespace)
        let repo = FakeSettingsRepository()
        repo.shouldFail = true
        let first = model(harness, repo)
        await first.setAnalyticsConsent(false)
        #expect(harness.defaults.object(forKey: pendingKey) != nil)

        // A read that already holds false settles it without a PATCH.
        repo.shouldFail = false
        repo.stubbedAnalyticsParticipation = .recorded(false)
        let relaunched = model(harness, repo)
        await relaunched.load()
        #expect(repo.patchedAnalyticsParticipation.isEmpty)
        #expect(relaunched.analyticsConsentIssue == nil)
        #expect(harness.defaults.object(forKey: pendingKey) == nil)

        // Opting out again (unconfirmed), then back in (confirmed): nothing pending.
        repo.shouldFail = true
        await relaunched.setAnalyticsConsent(false)
        #expect(harness.defaults.object(forKey: pendingKey) != nil)
        repo.shouldFail = false
        await relaunched.setAnalyticsConsent(true)
        #expect(harness.defaults.object(forKey: pendingKey) == nil)
        #expect(relaunched.analyticsConsentEnabled)
    }

    @Test("a server answer makes the row known: a read that holds a value, and a confirmed change")
    @MainActor
    func aServerAnswerMakesTheRowKnown() async throws {
        for (value, word) in [(false, String(localized: "Off")), (true, String(localized: "On"))] {
            // A fresh device whose first read answers with a value.
            let read = try ConsentHarness(accountID: "v4-08-read-\(value)")
            defer { read.tearDown() }
            let reading = FakeSettingsRepository()
            reading.stubbedAnalyticsParticipation = .recorded(value)
            let fresh = model(read, reading)
            #expect(!fresh.analyticsParticipationKnown)
            await fresh.load()
            #expect(fresh.analyticsParticipationKnown, "a read that said \(value) left the row unknown")
            #expect(rendered(fresh) == word)

            // A device whose read failed, then a change the server echoed.
            let changed = try ConsentHarness(accountID: "v4-08-patch-\(value)")
            defer { changed.tearDown() }
            let patching = FakeSettingsRepository()
            patching.shouldFail = true
            let unknown = model(changed, patching)
            await unknown.load()
            #expect(!unknown.analyticsParticipationKnown, "precondition: the read failed")
            patching.shouldFail = false
            await unknown.setAnalyticsConsent(value)
            #expect(patching.patchedAnalyticsParticipation == [value])
            #expect(unknown.analyticsParticipationKnown, "a confirmed change to \(value) left the row unknown")
            #expect(rendered(unknown) == word)
        }
    }

    @Test("the row draws the unknown-state menu, never the toggle, until a server value is known")
    @MainActor
    func theRowDrawsNoToggleWhileUnknown() async throws {
        let harness = try ConsentHarness(accountID: "v4-08-drawn-row")
        defer { harness.tearDown() }
        let repo = FakeSettingsRepository()
        repo.shouldFail = true
        let settings = model(harness, repo)
        await settings.load()
        #expect(!settings.analyticsParticipationKnown, "precondition: the read failed")
        #expect(!settings.analyticsParticipationConfirmed, "a toggle drawn now would show Off")
        #expect(drawnControls(settings) == ["Menu"], "the row drew a toggle for a value nobody read")

        repo.shouldFail = false
        await settings.load()
        #expect(settings.analyticsParticipationKnown)
        #expect(drawnControls(settings) == ["Toggle"], "control: a known value draws the toggle")
    }

    /// The controls the row's view value holds for this model, read through
    /// `Mirror`: the `Toggle` and the unknown-state `Menu` are the two branches
    /// of `analyticsConsentRow`, and only the branch taken is stored.
    @MainActor
    private func drawnControls(_ model: SettingsModel) -> Set<String> {
        var found: Set<String> = []
        func walk(_ value: Any, depth: Int) {
            guard depth < 64 else { return }
            let name = String(describing: type(of: value))
            if name.hasPrefix("Toggle<") { found.insert("Toggle") }
            if name.hasPrefix("Menu<") { found.insert("Menu") }
            for child in Mirror(reflecting: value).children { walk(child.value, depth: depth + 1) }
        }
        walk(SettingsView(planState: .unknown, onRetryPlan: nil, settingsModel: model).analyticsConsentRow, depth: 0)
        return found
    }
}
