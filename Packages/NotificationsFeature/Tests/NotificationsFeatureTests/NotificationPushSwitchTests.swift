import CoreKit
import Foundation
@testable import NotificationsFeature
import Persistence
import Testing

/// iOS's side of the permission: one answer, changed only when somebody asks.
/// `holdsPrompt` keeps the prompt open until `answerPrompt()`.
@MainActor
private final class PromptingPermission: NotificationAuthorizerProtocol {
    var status: NotificationPermissionStatus
    let answer: NotificationPermissionStatus
    let holdsPrompt: Bool
    private(set) var requests = 0
    private var openPrompt: CheckedContinuation<Void, Never>?

    init(_ status: NotificationPermissionStatus, answer: NotificationPermissionStatus = .authorized, holdsPrompt: Bool = false) {
        self.status = status
        self.answer = answer
        self.holdsPrompt = holdsPrompt
    }

    var promptIsOpen: Bool { openPrompt != nil }

    func answerPrompt() {
        openPrompt?.resume()
        openPrompt = nil
    }

    func currentStatus() async -> NotificationPermissionStatus { status }

    func requestAuthorization() async -> NotificationAuthorizationOutcome {
        requests += 1
        if holdsPrompt, requests == 1 { await withCheckedContinuation { openPrompt = $0 } }
        status = answer
        return answer == .authorized ? .granted : .denied
    }

    func requestProvisionalAuthorization() async -> NotificationAuthorizationOutcome { .denied }
}

/// The server pushes only while `settings.notifications.channels.push` is true
/// (`push-fanout-core.ts`), so allowing notifications in the app must turn that
/// switch on too, and nothing but the reader's own action may.
@Suite("Allowing notifications turns the account's push switch on")
@MainActor
struct NotificationPushSwitchTests {

    private static let pushOff = NotificationPreferences.fixture(channels: .init(push: false, email: true))

    private let defaults = UserDefaults(suiteName: "NotificationPushSwitchTests.\(UUID().uuidString)")!

    private func model(
        _ repo: FakeNotificationPreferencesRepository,
        _ system: PromptingPermission,
        account: String = "a"
    ) -> NotificationSettingsModel {
        let model = NotificationSettingsModel(
            repository: repo,
            authorizer: system,
            pendingStore: KeyValueStore(defaults: defaults, keyPrefix: "account.\(account)."),
            deviceTimeZone: { "America/Toronto" }
        )
        // As the registration manager asks: only while iOS says it was never asked.
        model.systemPermissionRequest = {
            if system.status == .notDetermined { _ = await system.requestAuthorization() }
        }
        return model
    }

    @Test("granted: the switch goes on, is sent, and the screen agrees")
    func grantedTurnsTheSwitchOn() async {
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let model = model(repo, PromptingPermission(.notDetermined))
        await model.onAppear()

        await model.requestPermission()
        #expect(model.preferences?.channels.push == true)
        await model.waitForPendingSave()

        #expect(repo.savedPatches == [NotificationPreferencesPatch(channelsPush: true)])
        #expect(model.confirmedPreferences?.channels.push == true)
        #expect(model.syncState == .synced)
    }

    @Test("denied: nothing is changed or sent")
    func deniedChangesNothing() async {
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let model = model(repo, PromptingPermission(.notDetermined, answer: .denied))
        await model.onAppear()

        await model.requestPermission()
        await model.waitForPendingSave()

        #expect(repo.saveAttempts == 0)
        #expect(!model.hasUnsyncedChanges)
        #expect(model.preferences?.channels.push == false)
    }

    @Test("already allowed in iOS when the button is tapped: the switch still goes on")
    func alreadyAllowedStillTurnsTheSwitchOn() async {
        let system = PromptingPermission(.notDetermined)
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let model = model(repo, system)
        await model.onAppear()
        #expect(model.offersPermissionRequest)

        system.status = .authorized
        await model.requestPermission()
        await model.waitForPendingSave()

        #expect(system.requests == 0)
        #expect(repo.savedPatches == [NotificationPreferencesPatch(channelsPush: true)])
    }

    @Test("allowed offline: the change is kept and sent by the next launch of the same account")
    func offlineGrantSurvivesARelaunch() async {
        let system = PromptingPermission(.notDetermined)
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let first = model(repo, system)
        await first.onAppear()
        repo.saveError = .offline
        await first.requestPermission()
        await first.waitForPendingSave()
        #expect(repo.savedPatches.isEmpty)
        #expect(first.preferences?.channels.push == true)

        repo.saveError = nil
        let relaunched = model(repo, system)
        await relaunched.onAppear()
        #expect(relaunched.preferences?.channels.push == true)
        await relaunched.waitForPendingSave()

        #expect(repo.savedPatches == [NotificationPreferencesPatch(channelsPush: true)])
    }

    @Test("allowed before the server's values are known: nothing is sent until they load, then the switch goes on")
    func grantBeforeTheLoadWaitsForIt() async {
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        repo.fetchError = .offline
        let model = model(repo, PromptingPermission(.notDetermined))
        await model.onAppear()
        #expect(model.preferences == nil)

        await model.requestPermission()
        #expect(repo.saveAttempts == 0, "a PATCH was sent while the server's values are unknown")
        #expect(model.preferences == nil, "unknown preferences were shown")
        #expect(model.hasUnsyncedChanges)

        repo.fetchError = nil
        await model.onAppear()
        #expect(model.preferences?.channels.push == true)
        await model.waitForPendingSave()
        #expect(repo.savedPatches == [NotificationPreferencesPatch(channelsPush: true)])
        #expect(model.preferences?.reminderTimeLocal == Self.pushOff.reminderTimeLocal)
    }

    @Test("a switch the reader turned off stays off through a launch, a refresh and a foreground")
    func aSwitchTurnedOffStaysOff() async {
        let system = PromptingPermission(.notDetermined)
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let first = model(repo, system)
        await first.onAppear()
        await first.requestPermission()
        await first.waitForPendingSave()
        first.update { $0.channels.push = false }
        await first.waitForPendingSave()
        let sent = repo.savedPatches.count

        await first.onForeground()
        await first.retry()
        let relaunched = model(repo, system)
        await relaunched.onAppear()
        await relaunched.onForeground()
        await relaunched.waitForPendingSave()

        #expect(relaunched.permissionStatus == .authorized)
        #expect(relaunched.preferences?.channels.push == false)
        #expect(repo.stubbedPreferences.channels.push == false)
        #expect(repo.savedPatches.count == sent)
    }

    @Test("the switch counts as on only once the server confirmed it")
    func switchIsOnOnlyWhenConfirmed() async {
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let model = model(repo, PromptingPermission(.authorized))
        #expect(model.accountPushSwitch == .unknown)
        await model.onAppear()
        #expect(model.accountPushSwitch == .off)

        repo.saveError = .offline
        await model.requestPermission()
        await model.waitForPendingSave()
        #expect(model.accountPushSwitch == .turningOn)

        repo.saveError = nil
        await model.retry()
        await model.waitForPendingSave()
        #expect(model.accountPushSwitch == .on)

        // Turned off without a connection: the server still sends until it knows.
        repo.saveError = .offline
        model.update { $0.channels.push = false }
        await model.waitForPendingSave()
        #expect(model.accountPushSwitch == .on)
    }

    /// A refused change is kept on the phone but never sent again by itself, so
    /// waiting for the server would never end.
    @Test("a switch the server refused reads as off, and another tap sends it again")
    func refusedSwitchIsOff() async {
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let model = model(repo, PromptingPermission(.authorized))
        await model.onAppear()
        repo.saveError = .invalidInput("invalid_notification_prefs")
        await model.requestPermission()
        await model.waitForPendingSave()
        #expect(model.accountPushSwitch == .off)

        repo.saveError = nil
        await model.requestPermission()
        await model.waitForPendingSave()
        #expect(repo.savedPatches == [NotificationPreferencesPatch(channelsPush: true)])
        #expect(model.accountPushSwitch == .on)
    }

    @Test("a switch turned on while the server's values are unknown waits for the server")
    func unsentSwitchBeforeTheLoadIsTurningOn() async {
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        repo.fetchError = .offline
        let model = model(repo, PromptingPermission(.notDetermined))
        await model.onAppear()
        #expect(model.accountPushSwitch == .unknown)
        await model.requestPermission()
        #expect(model.accountPushSwitch == .turningOn)
    }

    @Test("one account's grant never reaches another account on the same phone")
    func accountsAreIsolated() async {
        let system = PromptingPermission(.notDetermined)
        let repoA = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let modelA = model(repoA, system, account: "a")
        await modelA.onAppear()
        repoA.saveError = .offline
        await modelA.requestPermission()
        await modelA.waitForPendingSave()
        await modelA.cancelAndReset()

        let repoB = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let modelB = model(repoB, system, account: "b")
        await modelB.onAppear()
        await modelB.onForeground()
        await modelB.waitForPendingSave()
        #expect(repoB.saveAttempts == 0)
        #expect(modelB.preferences?.channels.push == false)

        // A's owed change is still A's.
        repoA.saveError = nil
        let returned = model(repoA, system, account: "a")
        await returned.onAppear()
        await returned.waitForPendingSave()
        #expect(repoA.savedPatches == [NotificationPreferencesPatch(channelsPush: true)])
    }

    @Test("an answer that arrives after the session ended writes nothing")
    func lateAnswerWritesNothing() async {
        let system = PromptingPermission(.notDetermined, holdsPrompt: true)
        let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
        let model = model(repo, system)
        await model.onAppear()

        let tap = Task { await model.requestPermission() }
        for _ in 0..<1_000 where !system.promptIsOpen { await Task.yield() }
        #expect(system.promptIsOpen, "the tap never reached iOS")
        await model.cancelAndReset()
        system.answerPrompt()
        await tap.value

        #expect(repo.saveAttempts == 0)
        #expect(!model.hasUnsyncedChanges)
        #expect(model.loadState == .notLoaded)
    }

    @Test("the onboarding answer turns the switch on when iOS allowed it, and leaves it alone when it did not")
    func onboardingAnswerCarriesTheSwitch() async {
        for allowed in [true, false] {
            let account = "onboarding-\(allowed)"
            let repo = FakeNotificationPreferencesRepository(preferences: Self.pushOff)
            let model = model(repo, PromptingPermission(allowed ? .authorized : .denied), account: account)
            await model.onAppear()

            model.applyReadingReminderAnswer(reminderTimeLocal: "07:30", enabled: allowed)
            await model.waitForPendingSave()

            #expect(repo.savedPatches.last?.reminderTimeLocal == "07:30")
            #expect(repo.savedPatches.last?.channelsPush == (allowed ? true : nil))
            #expect(model.preferences?.channels.push == allowed)
        }
    }
}

/// iOS can allow notifications without the app turning the switch on: in iOS
/// Settings, or in an earlier app version. Settings must not call that "On".
@Suite("Settings says when only the account's push switch is off")
struct PushSwitchSummaryTests {

    /// The server pushes only while the account's `channels.push` is true, so a
    /// registered device alone is not "On".
    @Test("a registered device with the account's push switch off is not On, and offers Turn On")
    func accountSwitchOffIsNotOn() {
        for permission: NotificationPermissionStatus in [.authorized, .provisional] {
            let summary = PushDeliverySummary(
                permission: permission, registration: .registered, accountPush: .off
            )
            #expect(summary.isDelivering == false)
            #expect(summary.statusLabel == "Reminders only")
            // Email has its own switch, so only the pushes are off.
            #expect(summary.detail?.contains("Other push notifications") == true)
            #expect(summary.showsTurnOn)
            #expect(summary.showsRetry == false)
            #expect(summary.showsSystemSettings == false)
        }
    }

    @Test("a switch the server has not confirmed yet is neither On nor offered again")
    func unconfirmedSwitchIsTurningOn() {
        let summary = PushDeliverySummary(permission: .authorized, registration: .registered, accountPush: .turningOn)
        #expect(summary.isDelivering == false)
        #expect(summary.statusLabel == "Turning on")
        #expect(summary.detail != nil)
        #expect(!summary.showsTurnOn)
    }

    @Test("a switch that is on, or not known yet, changes nothing")
    func accountSwitchOnOrUnknownKeepsTheDeviceState() {
        for known: AccountPushSwitch in [.on, .unknown] {
            let summary = PushDeliverySummary(
                permission: .authorized, registration: .registered, accountPush: known
            )
            #expect(summary == PushDeliverySummary(permission: .authorized, registration: .registered))
            #expect(summary.statusLabel == "On")
        }
        // What this device still lacks is said first: the switch cannot help yet.
        for registration: DeviceRegistrationState in [.unknown, .awaitingToken, .registering, .failed] {
            #expect(
                PushDeliverySummary(permission: .authorized, registration: registration, accountPush: .off)
                    == PushDeliverySummary(permission: .authorized, registration: registration)
            )
        }
        #expect(
            PushDeliverySummary(permission: .denied, registration: .registered, accountPush: .off)
                == PushDeliverySummary(permission: .denied, registration: .registered)
        )
    }
}
