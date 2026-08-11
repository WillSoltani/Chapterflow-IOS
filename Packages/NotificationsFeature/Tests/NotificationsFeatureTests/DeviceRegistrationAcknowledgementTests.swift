import Testing
import Foundation
@testable import NotificationsFeature
import CoreKit
import Models
import Networking

// MARK: - Acknowledgement contract

@Suite("Device registration — backend acknowledgement")
struct DeviceRegistrationAcknowledgementTests {

    @Test("register rejects a 200 that does not acknowledge the device")
    func registerRequiresAcknowledgement() async {
        let client = MockAPIClient()
        await client.setStub(
            .success(Data(#"{"registered":false,"reason":"invalid_input"}"#.utf8)),
            for: "/book/me/devices/register"
        )
        let repository = LiveDeviceRegistrationRepository(apiClient: client)

        await #expect(throws: (any Error).self) {
            try await repository.register(apnsToken: "aabbccdd")
        }
    }

    @Test("unregister rejects a 200 that does not acknowledge removal")
    func unregisterRequiresAcknowledgement() async {
        let client = MockAPIClient()
        await client.setStub(
            .success(Data(#"{"unregistered":false}"#.utf8)),
            for: "/book/me/devices/unregister"
        )
        let repository = LiveDeviceRegistrationRepository(apiClient: client)

        await #expect(throws: (any Error).self) {
            try await repository.unregister(apnsToken: "aabbccdd")
        }
    }

    @Test("an acknowledgement-free 200 body is not treated as success")
    func absentFlagIsNotAcknowledgement() async {
        let client = MockAPIClient()
        await client.setStub(.success(Data("{}".utf8)), for: "/book/me/devices/register")
        let repository = LiveDeviceRegistrationRepository(apiClient: client)

        await #expect(throws: DeviceRegistrationRejection.notAcknowledged) {
            try await repository.register(apnsToken: "aabbccdd")
        }
    }

    @Test("an acknowledged register and unregister succeed")
    func acknowledgedCallsSucceed() async throws {
        let client = MockAPIClient()
        await client.setStub(
            .success(Data(#"{"registered":true}"#.utf8)),
            for: "/book/me/devices/register"
        )
        await client.setStub(
            .success(Data(#"{"unregistered":true}"#.utf8)),
            for: "/book/me/devices/unregister"
        )
        let repository = LiveDeviceRegistrationRepository(apiClient: client)

        try await repository.register(apnsToken: "aabbccdd")
        try await repository.unregister(apnsToken: "aabbccdd")
    }
}

// MARK: - Durability across relaunch

// Nested inside the existing serialized manager suite on purpose: every
// `APNSRegistrationManager` attaches to the process-wide
// `APNSRegistrationBridge.shared`, so a manager suite running in parallel with
// another one silently steals token delivery from it. Nesting inherits
// `.serialized` and keeps that shared resource single-owner during tests.
extension APNSRegistrationManagerDedupTests {

@Suite("Device registration — durability")
@MainActor
struct DeviceRegistrationDurabilityTests {

    @Test("a registration that failed offline is retried after relaunch")
    func failedRegistrationSurvivesRelaunch() async {
        let suiteName = "test-apns-durable-relaunch"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let repository = FakeDeviceRegistrationRepository()
        repository.shouldFailRegistration = true
        let authorizer = MockNotificationAuthorizer()
        authorizer.stubbedStatus = .authorized

        let first = APNSRegistrationManager(
            authorizer: authorizer,
            repository: repository,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        first.start()
        defer { first.stopAndReset() }
        await first.handleTokenReceived(Data([0xAB, 0xCD]))
        await first.waitForPendingOperations()
        // Never acknowledged, so nothing may be claimed as registered.
        #expect(first.storedToken == nil)
        // App is killed with the user's "notifications on" claim unfulfilled.
        first.stopAndReset()

        // Relaunch, same account, network recovered.
        repository.shouldFailRegistration = false
        let second = APNSRegistrationManager(
            authorizer: authorizer,
            repository: repository,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        second.start()
        defer { second.stopAndReset() }
        await second.waitForPendingOperations()

        #expect(repository.registeredTokens.contains("abcd"))
        #expect(second.storedToken == "abcd")
        #expect(second.registrationState == .registered)
        #expect(second.retainedRegistrationClaim == nil)
    }

    @Test("a failed registration is retained with one stable mutation id")
    func failedRegistrationRetainsStableIdentity() async {
        let suiteName = "test-apns-durable-identity"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let repository = FakeDeviceRegistrationRepository()
        repository.shouldFailRegistration = true
        let authorizer = MockNotificationAuthorizer()
        authorizer.stubbedStatus = .authorized

        let manager = APNSRegistrationManager(
            authorizer: authorizer,
            repository: repository,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        manager.start()
        defer { manager.stopAndReset() }
        await manager.handleTokenReceived(Data([0xAB, 0xCD]))
        await manager.waitForPendingOperations()

        let firstClaim = manager.retainedRegistrationClaim
        #expect(firstClaim?.apnsToken == "abcd")
        #expect(manager.registrationState == .failed)

        // Repeated action: retrying replays the SAME logical mutation.
        await manager.retryRegistration()
        #expect(manager.retainedRegistrationClaim == firstClaim)
        #expect(manager.registrationState == .failed)

        repository.shouldFailRegistration = false
        await manager.retryRegistration()
        #expect(manager.registrationState == .registered)
        #expect(manager.retainedRegistrationClaim == nil)
        #expect(manager.storedToken == "abcd")
    }

    @Test("an unacknowledged registration never claims delivery for account B")
    func accountSwitchDoesNotInheritRegistration() async {
        let suiteName = "test-apns-account-switch"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let repository = FakeDeviceRegistrationRepository()
        let authorizer = MockNotificationAuthorizer()
        authorizer.stubbedStatus = .authorized

        let accountA = APNSRegistrationManager(
            authorizer: authorizer,
            repository: repository,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        accountA.start()
        defer { accountA.stopAndReset() }
        await accountA.handleTokenReceived(Data([0xAB, 0xCD]))
        await accountA.waitForPendingOperations()
        #expect(accountA.registrationState == .registered)

        #expect(await accountA.handleSignOut() == .unregistered)
        #expect(accountA.storedToken == nil)
        #expect(accountA.registrationState == .unknown)
        accountA.stopAndReset()

        // Account B starts before APNs delivers anything of its own.
        let accountB = APNSRegistrationManager(
            authorizer: authorizer,
            repository: repository,
            storageNamespace: "acct-b",
            defaults: defaults
        )
        accountB.start()
        defer { accountB.stopAndReset() }
        await accountB.waitForPendingOperations()

        #expect(accountB.storedToken == nil)
        #expect(accountB.registrationState != .registered)
        #expect(accountB.deliverySummary.isDelivering == false)
    }

    @Test("permission alone never renders as delivering")
    func permissionAloneIsNotDelivery() async {
        let suiteName = "test-apns-permission-only"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let repository = FakeDeviceRegistrationRepository()
        let authorizer = MockNotificationAuthorizer()
        authorizer.stubbedStatus = .authorized
        let manager = APNSRegistrationManager(
            authorizer: authorizer,
            repository: repository,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        manager.start()
        defer { manager.stopAndReset() }
        await manager.waitForPendingOperations()

        // The OS said yes; the backend has acknowledged nothing.
        #expect(manager.pushStatus == .authorized)
        #expect(manager.storedToken == nil)
        #expect(manager.registrationState == .awaitingToken)
        #expect(manager.deliverySummary.isDelivering == false)
        #expect(manager.deliverySummary.statusLabel != "On")
    }

    @Test("revoked permission clears the retained claim and reports off")
    func revokedPermissionClearsClaim() async {
        let suiteName = "test-apns-revoked"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let repository = FakeDeviceRegistrationRepository()
        repository.shouldFailRegistration = true
        let authorizer = MockNotificationAuthorizer()
        authorizer.stubbedStatus = .authorized
        let manager = APNSRegistrationManager(
            authorizer: authorizer,
            repository: repository,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        manager.start()
        defer { manager.stopAndReset() }
        await manager.handleTokenReceived(Data([0xAB, 0xCD]))
        await manager.waitForPendingOperations()
        #expect(manager.retainedRegistrationClaim != nil)

        authorizer.stubbedStatus = .denied
        manager.pause()
        manager.resume()
        await manager.waitForPendingOperations()

        #expect(manager.retainedRegistrationClaim == nil)
        #expect(manager.registrationState == .permissionMissing)
        #expect(manager.deliverySummary.isDelivering == false)
        #expect(manager.deliverySummary.showsSystemSettings)
    }
}

}

// MARK: - Delivery summary

@Suite("Push delivery summary")
struct PushDeliverySummaryTests {

    @Test("authorized permission without acknowledgement is not On")
    func authorizedWithoutAcknowledgement() {
        for state: DeviceRegistrationState in [.unknown, .awaitingToken, .registering, .failed] {
            let summary = PushDeliverySummary(permission: .authorized, registration: state)
            #expect(summary.isDelivering == false)
            #expect(summary.statusLabel != "On")
        }
    }

    @Test("only an acknowledged registration reports delivery")
    func acknowledgedReportsDelivery() {
        let summary = PushDeliverySummary(permission: .authorized, registration: .registered)
        #expect(summary.isDelivering)
        #expect(summary.statusLabel == "On")
        #expect(summary.showsRetry == false)
    }

    @Test("a failed registration offers an in-app retry, not a Settings trip")
    func failedOffersRetry() {
        let summary = PushDeliverySummary(permission: .authorized, registration: .failed)
        #expect(summary.showsRetry)
        #expect(summary.showsSystemSettings == false)
        #expect(summary.detail != nil)
    }

    @Test("denied permission routes to iOS Settings and never to retry")
    func deniedRoutesToSettings() {
        let summary = PushDeliverySummary(permission: .denied, registration: .registered)
        #expect(summary.isDelivering == false)
        #expect(summary.showsSystemSettings)
        #expect(summary.showsRetry == false)
    }

    @Test("VoiceOver label carries status and explanation, never a raw code")
    func accessibilityLabelIsHuman() {
        let summary = PushDeliverySummary(permission: .authorized, registration: .failed)
        #expect(summary.accessibilityLabel.hasPrefix("Notifications: "))
        #expect(summary.accessibilityLabel.contains("try again"))
    }
}

// MARK: - Inbox mutation durability

private let inboxSample: [AppNotification] = [
    AppNotification(
        notificationId: "n1",
        type: .badgeEarned,
        title: "Badge",
        body: "You earned a badge.",
        isRead: false,
        createdAt: "2024-01-16T10:00:00Z"
    )
]

@Suite("Notification inbox — mutation durability", .serialized)
struct NotificationInboxDurabilityTests {

    private static let readAllPath = "/book/me/notifications/read-all"
    private static let inboxPath = "/book/me/notifications"

    @Test("an offline mark-all-read is retried instead of being dropped")
    func offlineMarkAllReadIsRetained() async throws {
        let suiteName = "test-inbox-durable-markread"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = MockAPIClient()
        await client.setStub(.failure(.offline), for: Self.readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )

        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }

        // Network recovers and the inbox is refreshed. The user's claimed
        // mark-all-read must still reach the server.
        await client.setStub(.success(Data("{}".utf8)), for: Self.readAllPath)
        try await client.setStub(
            NotificationsResponse(notifications: inboxSample, unreadCount: 1),
            for: Self.inboxPath
        )
        _ = try await repository.fetchNotifications()

        let readAllAttempts = await client.recordedEndpoints
            .filter { $0.path == Self.readAllPath }
            .count
        #expect(readAllAttempts == 2)
    }
}
