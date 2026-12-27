import CoreKit
import Foundation
@testable import NotificationsFeature
import Persistence
import Testing

/// iOS's side of the permission: it holds one answer, and changes it only when
/// somebody asks. `holdsPrompt` keeps the prompt open until `answerPrompt()`.
@MainActor
private final class ScriptedSystemPermission: NotificationAuthorizerProtocol {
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
        // Only the first request can hold: a second one is the defect under test.
        if holdsPrompt, requests == 1 { await withCheckedContinuation { openPrompt = $0 } }
        status = answer
        return answer == .authorized ? .granted : .denied
    }

    func requestProvisionalAuthorization() async -> NotificationAuthorizationOutcome { .denied }
}

// Nested in the serialized manager suite: every manager attaches to the
// process-wide registration bridge.
extension APNSRegistrationManagerDedupTests {

@Suite("Turning on notifications after onboarding")
@MainActor
struct NotificationPermissionRequestTests {

    @MainActor
    private struct Session {
        let manager: APNSRegistrationManager
        let model: NotificationSettingsModel
        let repository = OrderedDeviceRegistrationRepository()

        init(_ system: ScriptedSystemPermission, acknowledgedToken: String? = nil) {
            let defaults = UserDefaults(suiteName: "test-permission-request-\(UUID().uuidString)")!
            if let acknowledgedToken {
                defaults.set(acknowledgedToken, forKey: "com.chapterflow.apns.v2.acct-a.last-token")
            }
            let manager = APNSRegistrationManager(
                authorizer: system, repository: repository, storageNamespace: "acct-a", defaults: defaults
            )
            let model = NotificationSettingsModel(
                repository: FakeNotificationPreferencesRepository(preferences: .fixtureDefault),
                authorizer: system,
                pendingStore: KeyValueStore(defaults: defaults, keyPrefix: "account.a.")
            )
            model.systemPermissionRequest = { await manager.requestPermission() }
            self.manager = manager
            self.model = model
        }

        func open() async {
            manager.start()
            await manager.waitForPendingOperations()
            await model.onAppear()
        }
    }

    @Test("the summary offers Turn On only for a permission iOS was never asked for")
    func summaryOffersTurnOnOnlyWhenNotDetermined() {
        #expect(PushDeliverySummary(permission: .notDetermined, registration: .permissionMissing).showsTurnOn)
        // Before the first read the answer is unknown, not "never asked".
        #expect(!PushDeliverySummary(permission: .notDetermined, registration: .unknown).showsTurnOn)
        for permission: NotificationPermissionStatus in [.authorized, .provisional, .denied, .ephemeral] {
            for registration: DeviceRegistrationState in [
                .unknown, .permissionMissing, .awaitingToken, .registering, .registered, .failed,
            ] {
                #expect(
                    !PushDeliverySummary(permission: permission, registration: registration).showsTurnOn,
                    "\(permission), \(registration)"
                )
            }
        }
    }

    @Test("Notification Settings offers Turn On only for a permission iOS was never asked for")
    func settingsScreenOffersTurnOnOnlyWhenNotDetermined() async {
        for status: NotificationPermissionStatus in [.notDetermined, .authorized, .provisional, .denied, .ephemeral] {
            let session = Session(ScriptedSystemPermission(status))
            #expect(!session.model.offersPermissionRequest, "offered before iOS was read")
            await session.open()
            #expect(session.model.offersPermissionRequest == (status == .notDetermined), "\(status)")
            session.manager.stopAndReset()
        }
    }

    @Test("no button without something to ask, and no request without a tap")
    func nothingAsksWithoutATap() async {
        let system = ScriptedSystemPermission(.notDetermined)
        let session = Session(system)
        await session.open()
        await session.model.onForeground()
        await session.manager.retryRegistration()
        session.manager.pause()
        session.manager.resume()
        await session.manager.waitForPendingOperations()
        #expect(system.requests == 0)

        session.model.systemPermissionRequest = nil
        #expect(!session.model.offersPermissionRequest)
        session.manager.stopAndReset()
    }

    @Test("granted: iOS is asked once, both statuses refresh and the device registers through the existing path")
    func grantedRegistersTheDevice() async {
        let system = ScriptedSystemPermission(.notDetermined)
        let session = Session(system)
        await session.open()

        await session.model.requestPermission()
        await session.manager.waitForPendingOperations()

        #expect(system.requests == 1)
        #expect(session.manager.pushStatus == .authorized)
        #expect(session.model.permissionStatus == .authorized)
        #expect(!session.model.offersPermissionRequest)
        // Granted, but no token yet: nothing may claim the device is on.
        #expect(session.manager.deliverySummary.statusLabel == "Checking")
        #expect(!session.manager.deliverySummary.isDelivering)

        APNSRegistrationBridge.shared.didReceiveToken(Data([0xAB, 0xCD]))
        await session.manager.waitForPendingOperations()
        #expect(session.repository.calls == ["register:abcd"])
        #expect(session.manager.deliverySummary.isDelivering)
        session.manager.stopAndReset()
    }

    @Test("granted with a token from an earlier registration: the server is asked to register it again")
    func grantedReassertsAStoredToken() async {
        let session = Session(ScriptedSystemPermission(.notDetermined), acknowledgedToken: "abcd")
        await session.open()
        #expect(session.repository.calls.isEmpty)

        await session.model.requestPermission()
        await session.manager.waitForPendingOperations()

        #expect(session.repository.calls == ["register:abcd"])
        #expect(session.manager.registrationState == .registered)
        session.manager.stopAndReset()
    }

    @Test("a second tap while the prompt is open, or after the answer, asks nothing")
    func doubleTapAsksOnce() async {
        let system = ScriptedSystemPermission(.notDetermined, holdsPrompt: true)
        let session = Session(system)
        await session.open()

        let first = Task { await session.model.requestPermission() }
        for _ in 0..<1_000 where !system.promptIsOpen { await Task.yield() }
        #expect(system.promptIsOpen, "the first tap never reached iOS")
        // One second tap on each of the two screens.
        await session.model.requestPermission()
        await session.manager.requestPermission()
        #expect(system.requests == 1)

        system.answerPrompt()
        await first.value
        await session.manager.requestPermission()
        await session.manager.waitForPendingOperations()
        await session.model.requestPermission()
        #expect(system.requests == 1)
        #expect(session.model.permissionStatus == .authorized)
        session.manager.stopAndReset()
    }

    @Test("denied: both screens show the off state with the iOS Settings link and nothing registers")
    func deniedShowsOff() async {
        let system = ScriptedSystemPermission(.notDetermined, answer: .denied)
        let session = Session(system)
        await session.open()

        await session.model.requestPermission()
        await session.manager.waitForPendingOperations()

        #expect(system.requests == 1)
        #expect(session.manager.deliverySummary.statusLabel == "Off")
        #expect(session.manager.deliverySummary.showsSystemSettings)
        #expect(!session.manager.deliverySummary.showsTurnOn)
        #expect(session.model.permissionStatus == .denied)
        #expect(!session.model.offersPermissionRequest)
        #expect(session.repository.calls.isEmpty)
        session.manager.stopAndReset()
    }

    @Test("an answer that arrives after the session ended registers nothing")
    func lateAnswerAfterSessionEndIsIgnored() async {
        let system = ScriptedSystemPermission(.notDetermined, holdsPrompt: true)
        let session = Session(system, acknowledgedToken: "abcd")
        await session.open()

        let tap = Task { await session.manager.requestPermission() }
        for _ in 0..<1_000 where !system.promptIsOpen { await Task.yield() }
        #expect(system.promptIsOpen, "the tap never reached iOS")
        session.manager.stopAndReset()
        system.answerPrompt()
        await tap.value
        await session.manager.waitForPendingOperations()

        #expect(session.manager.pushStatus == .notDetermined)
        #expect(session.repository.calls.isEmpty)
    }

    @Test("a permission changed outside the app while the screen is open is reflected")
    func outsideChangeIsReflected() async {
        let system = ScriptedSystemPermission(.notDetermined)
        let session = Session(system)
        await session.open()
        #expect(session.model.offersPermissionRequest)
        #expect(session.manager.deliverySummary.showsTurnOn)

        system.status = .denied
        await session.model.onForeground()
        await session.manager.retryRegistration()

        #expect(session.model.permissionStatus == .denied)
        #expect(!session.model.offersPermissionRequest)
        #expect(!session.manager.deliverySummary.showsTurnOn)
        #expect(system.requests == 0)
        session.manager.stopAndReset()
    }

    // The macOS test host does not expose the iPhone form, so the wiring of the
    // row is read from source, as in `NotificationAccessibilityOrderTests`.
    @Test("the permission section draws the button from the model's one offer")
    func permissionSectionDrawsTheButton() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/NotificationsFeature/NotificationSettingsView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try #require(source.range(of: "if model.offersPermissionRequest {"))
        let end = try #require(source.range(of: "} header: {", range: start.upperBound..<source.endIndex))
        let row = source[start.lowerBound..<end.lowerBound]
        #expect(row.contains("await model.requestPermission()"))
        #expect(row.contains("Label(\"Turn On Notifications\""))
        #expect(row.contains(".cfTapTarget()"))
        #expect(row.contains(".accessibilityLabel(\"Turn On Notifications\")"))
    }
}

}
