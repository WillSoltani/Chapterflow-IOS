import Testing
import Foundation
@testable import NotificationsFeature
import CoreKit

// MARK: - Mock authorizer

/// In-memory mock that never touches UNUserNotificationCenter.
final class MockNotificationAuthorizer: NotificationAuthorizerProtocol, @unchecked Sendable {
    var stubbedStatus: NotificationPermissionStatus = .notDetermined
    var stubbedOutcome: NotificationAuthorizationOutcome = .granted

    private(set) var requestAuthorizationCallCount = 0
    private(set) var requestProvisionalCallCount = 0
    private(set) var currentStatusCallCount = 0

    func currentStatus() async -> NotificationPermissionStatus {
        currentStatusCallCount += 1
        return stubbedStatus
    }

    func requestAuthorization() async -> NotificationAuthorizationOutcome {
        requestAuthorizationCallCount += 1
        return stubbedOutcome
    }

    func requestProvisionalAuthorization() async -> NotificationAuthorizationOutcome {
        requestProvisionalCallCount += 1
        return .provisional
    }
}

// MARK: - Session teardown removal claim (CL-037, invariants 10-11a)

// Nested in the serialized manager suite for the same reason as
// `DeviceRegistrationDurabilityTests`: every manager attaches to the
// process-wide registration bridge. The mock authorizer above moved here with
// the deletion of `NotificationPrimingCoordinatorTests` (invariant 28).
extension APNSRegistrationManagerDedupTests {

/// The teardown that does NOT quiesce (`SessionPrivateGraph.invalidate()`, the
/// path session expiry and Reauth "Sign In Again" take) can send nothing, so it
/// keeps a durable, account-namespaced claim to delete this device's row.
@Suite("Device registration — session teardown claim")
@MainActor
struct DeviceRegistrationAcknowledgementTests {

    private func makeManager(
        _ namespace: String,
        _ repository: OrderedDeviceRegistrationRepository,
        _ defaults: UserDefaults
    ) -> APNSRegistrationManager {
        let authorizer = MockNotificationAuthorizer()
        authorizer.stubbedStatus = .authorized
        return APNSRegistrationManager(
            authorizer: authorizer, repository: repository, storageNamespace: namespace, defaults: defaults
        )
    }

    private func freshDefaults(_ name: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("teardown without an acknowledged unregister retains a removal claim for the stored token")
    func teardownRetainsRemovalClaim() async {
        let suite = "test-apns-teardown-claim"
        let defaults = freshDefaults(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = OrderedDeviceRegistrationRepository()
        let manager = makeManager("acct-a", repository, defaults)
        manager.start()
        await manager.handleTokenReceived(Data([0xAB, 0xCD]))
        await manager.waitForPendingOperations()
        #expect(manager.storedToken == "abcd")
        let callsBeforeTeardown = repository.calls

        // What `invalidate()` does: claim, then reset. No transport.
        manager.retainRemovalClaimForTeardown()
        manager.stopAndReset()

        #expect(manager.retainedRemovalClaim?.apnsToken == "abcd")
        #expect(repository.calls == callsBeforeTeardown, "the teardown claim sent a request")
    }

    @Test("teardown after an acknowledged unregister claims nothing")
    func acknowledgedRemovalLeavesNoClaim() async {
        let suite = "test-apns-teardown-acknowledged"
        let defaults = freshDefaults(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = OrderedDeviceRegistrationRepository()
        let manager = makeManager("acct-a", repository, defaults)
        manager.start()
        await manager.handleTokenReceived(Data([0xAB, 0xCD]))
        await manager.waitForPendingOperations()

        #expect(await manager.handleSignOut() == .unregistered)
        manager.retainRemovalClaimForTeardown()
        manager.stopAndReset()

        #expect(manager.retainedRemovalClaim == nil)
        #expect(manager.storedToken == nil)
    }

    @Test("teardown during an unacknowledged registration claims its token and drops the registration")
    func teardownClaimsAnUnacknowledgedRegistration() async {
        let suite = "test-apns-teardown-inflight"
        let defaults = freshDefaults(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = OrderedDeviceRegistrationRepository()
        let manager = makeManager("acct-a", repository, defaults)
        manager.start()
        // The register request may have reached the backend; its answer did not
        // reach us, so no token is stored and the registration is still owed.
        repository.failTransport = true
        await manager.handleTokenReceived(Data([0xAB, 0xCD]))
        await manager.waitForPendingOperations()
        #expect(manager.storedToken == nil)
        #expect(manager.retainedRegistrationClaim?.apnsToken == "abcd")

        manager.retainRemovalClaimForTeardown()
        manager.stopAndReset()

        // The row that may exist is claimed for removal, and the owed
        // registration is gone, so no replay can re-create what the claim deletes.
        #expect(manager.retainedRemovalClaim?.apnsToken == "abcd")
        #expect(manager.retainedRegistrationClaim == nil)

        // The same account's next start sends the removal and registers nothing
        // it was not handed again.
        repository.failTransport = false
        let next = makeManager("acct-a", repository, defaults)
        next.start()
        defer { next.stopAndReset() }
        await next.waitForPendingOperations()
        #expect(repository.calls == ["unregister:abcd"], "the next start replayed \(repository.calls)")
        #expect(next.retainedRemovalClaim == nil)
    }

    @Test("the claim is drained only by the same account's next start, before registration")
    func claimDrainsOnlyForTheSameAccountBeforeRegistration() async {
        let suite = "test-apns-teardown-drain"
        let defaults = freshDefaults(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = OrderedDeviceRegistrationRepository()

        let accountA = makeManager("acct-a", repository, defaults)
        accountA.start()
        await accountA.handleTokenReceived(Data([0xAB, 0xCD]))
        await accountA.waitForPendingOperations()
        accountA.retainRemovalClaimForTeardown()
        accountA.stopAndReset()

        // Account B on the same device neither reads, drains nor clears A's claim.
        let accountB = makeManager("acct-b", repository, defaults)
        accountB.start()
        await accountB.waitForPendingOperations()
        #expect(!repository.calls.contains("unregister:abcd"))
        #expect(accountB.retainedRemovalClaim == nil)
        accountB.stopAndReset()
        #expect(makeManager("acct-a", repository, defaults).retainedRemovalClaim?.apnsToken == "abcd")

        // A's next start, offline: the claim stays until the backend acknowledges.
        repository.failTransport = true
        let offline = makeManager("acct-a", repository, defaults)
        offline.start()
        await offline.waitForPendingOperations()
        #expect(offline.retainedRemovalClaim?.apnsToken == "abcd")
        offline.stopAndReset()

        // A's next start, online: the removal is sent first, then A registers.
        repository.failTransport = false
        let againA = makeManager("acct-a", repository, defaults)
        againA.start()
        defer { againA.stopAndReset() }
        await againA.waitForPendingOperations()
        await againA.handleTokenReceived(Data([0xAB, 0xCD]))
        await againA.waitForPendingOperations()

        #expect(againA.retainedRemovalClaim == nil)
        let drained = repository.calls.lastIndex(of: "unregister:abcd")
        let registered = repository.calls.lastIndex(of: "register:abcd")
        #expect(drained != nil, "the owed removal was never sent")
        #expect(registered != nil, "the new registration was never sent")
        if let drained, let registered {
            #expect(drained < registered, "A registered before its owed removal was drained")
        }
    }
}

}

/// Records every transport call in order, so a test can say which came first.
final class OrderedDeviceRegistrationRepository: DeviceRegistrationRepository, @unchecked Sendable {
    private(set) var calls: [String] = []
    /// Offline: every call fails.
    var failTransport = false

    func register(apnsToken: String) async throws {
        if failTransport { throw AppError.offline }
        calls.append("register:\(apnsToken)")
    }

    func unregister(apnsToken: String) async throws {
        if failTransport { throw AppError.offline }
        calls.append("unregister:\(apnsToken)")
    }
}
