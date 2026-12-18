import Testing
import Foundation
@testable import NotificationsFeature
import CoreKit
import Models
import Networking

// MARK: - Fixtures

private let inboxPath = "/book/me/notifications"
private let readAllPath = "/book/me/notifications/read-all"

private func item(_ id: String, createdAt: String, isRead: Bool = false) -> AppNotification {
    AppNotification(
        notificationId: id,
        type: .reviewDue,
        title: "Review",
        body: "Cards ready.",
        isRead: isRead,
        createdAt: createdAt
    )
}

/// What the user could see on Monday when they asked for mark-all-read.
private let mondayItems: [AppNotification] = [
    item("m1", createdAt: "2026-06-01T09:00:00Z"),
    item("m2", createdAt: "2026-06-01T08:00:00Z"),
]

/// Notifications that arrived AFTER the claim and that the user has never seen.
private let laterItems: [AppNotification] = [
    item("l1", createdAt: "2026-06-07T09:00:00Z"),
    item("l2", createdAt: "2026-06-06T09:00:00Z"),
    item("l3", createdAt: "2026-06-05T09:00:00Z"),
    item("l4", createdAt: "2026-06-04T09:00:00Z"),
    item("l5", createdAt: "2026-06-03T09:00:00Z"),
]

// MARK: - Scope of a retained mark-all-read

@Suite("Notification inbox — retained mark-all-read scope", .serialized)
struct NotificationInboxClaimScopeTests {

    private func makeDefaults(_ suiteName: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("a retained mark-all-read never consumes notifications that arrived after it")
    func retainedClaimDoesNotConsumeNewerNotifications() async throws {
        let suiteName = "test-inbox-claim-scope-newer"
        let defaults = makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = MockAPIClient()
        // Monday: two unread items on screen, and the network is down.
        try await client.setStub(
            NotificationsResponse(notifications: mondayItems, unreadCount: 2),
            for: inboxPath
        )
        await client.setStub(.failure(.offline), for: readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        _ = try await repository.fetchNotifications()
        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }

        // Sunday: five notifications the user has never seen have arrived, and
        // the network is back.
        await client.setStub(.success(Data("{}".utf8)), for: readAllPath)
        try await client.setStub(
            NotificationsResponse(notifications: laterItems + mondayItems, unreadCount: 7),
            for: inboxPath
        )
        let response = try await repository.fetchNotifications().response

        let posts = await client.recordedEndpoints.filter { $0.path == readAllPath }.count
        // The deployed read-all route is unscoped: replaying it here would mark
        // the five unseen notifications read too.
        #expect(posts == 1)
        #expect(response.unreadCount == 7)
        // And the user is told the mutation never ran, rather than it vanishing.
        let state = await repository.markAllReadClaimState()
        #expect(state == .supersededByNewerNotifications)
    }

    @Test("a retained mark-all-read is still delivered when nothing newer arrived")
    func retainedClaimIsDeliveredWhenStillInScope() async throws {
        let suiteName = "test-inbox-claim-scope-deliver"
        let defaults = makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: mondayItems, unreadCount: 2),
            for: inboxPath
        )
        await client.setStub(.failure(.offline), for: readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        _ = try await repository.fetchNotifications()
        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }
        let retained = await repository.markAllReadClaimState()
        #expect(retained == .retained)

        await client.setStub(.success(Data("{}".utf8)), for: readAllPath)
        let response = try await repository.fetchNotifications().response

        let posts = await client.recordedEndpoints.filter { $0.path == readAllPath }.count
        #expect(posts == 2)
        // The POST is the acknowledgement, so all-read is server truth here.
        #expect(response.unreadCount == 0)
        #expect(response.notifications.filter { !$0.isRead }.isEmpty)
        let settled = await repository.markAllReadClaimState()
        #expect(settled == .none)
    }

    @Test("a permanently rejected mark-all-read is not replayed on every load")
    func permanentRejectionIsNotRetainedForever() async throws {
        let suiteName = "test-inbox-claim-scope-permanent"
        let defaults = makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: mondayItems, unreadCount: 2),
            for: inboxPath
        )
        await client.setStub(.failure(.forbidden), for: readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        _ = try await repository.fetchNotifications()
        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }

        _ = try await repository.fetchNotifications()
        _ = try await repository.fetchNotifications()

        let posts = await client.recordedEndpoints.filter { $0.path == readAllPath }.count
        // Only the user's own attempt. A rejection the server will repeat must
        // not add a doomed POST to every inbox load.
        #expect(posts == 1)
        let state = await repository.markAllReadClaimState()
        #expect(state == .abandoned)
    }

    @Test("a retained mark-all-read gives up after its attempt budget")
    func retainedClaimGivesUpAfterAttemptBudget() async throws {
        let suiteName = "test-inbox-claim-scope-attempts"
        let defaults = makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: mondayItems, unreadCount: 2),
            for: inboxPath
        )
        await client.setStub(.failure(.offline), for: readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        _ = try await repository.fetchNotifications()
        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }

        // Far more refreshes than the budget allows.
        for _ in 0..<12 {
            _ = try await repository.fetchNotifications()
        }

        let posts = await client.recordedEndpoints.filter { $0.path == readAllPath }.count
        #expect(posts == 1 + MarkAllReadClaimBudget.maxAttempts)
        let state = await repository.markAllReadClaimState()
        #expect(state == .abandoned)
    }

    @Test("a retained mark-all-read expires instead of living forever")
    func retainedClaimExpires() async throws {
        let suiteName = "test-inbox-claim-scope-ttl"
        let defaults = makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let monday = Date(timeIntervalSince1970: 1_780_000_000)
        nonisolated(unsafe) var clock = monday
        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: mondayItems, unreadCount: 2),
            for: inboxPath
        )
        await client.setStub(.failure(.offline), for: readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults,
            now: { clock }
        )
        _ = try await repository.fetchNotifications()
        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }

        // Two weeks later the network is fine again.
        clock = monday.addingTimeInterval(14 * 24 * 60 * 60)
        await client.setStub(.success(Data("{}".utf8)), for: readAllPath)
        _ = try await repository.fetchNotifications()

        let posts = await client.recordedEndpoints.filter { $0.path == readAllPath }.count
        #expect(posts == 1)
        let state = await repository.markAllReadClaimState()
        #expect(state == .abandoned)
    }

    @Test("cancelling the owed mark-all-read stops it from ever landing")
    func discardedClaimIsNeverReplayed() async throws {
        let suiteName = "test-inbox-claim-scope-discard"
        let defaults = makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: mondayItems, unreadCount: 2),
            for: inboxPath
        )
        await client.setStub(.failure(.offline), for: readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        _ = try await repository.fetchNotifications()
        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }

        await repository.discardMarkAllReadClaim()
        await client.setStub(.success(Data("{}".utf8)), for: readAllPath)
        _ = try await repository.fetchNotifications()

        let posts = await client.recordedEndpoints.filter { $0.path == readAllPath }.count
        #expect(posts == 1)
        let state = await repository.markAllReadClaimState()
        #expect(state == .none)
    }

    @Test("an unread item with an unreadable timestamp is never consumed by a replay")
    func unparseableTimestampCountsAsOutsideTheClaim() async throws {
        let suiteName = "test-inbox-claim-scope-unparseable"
        let defaults = makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: mondayItems, unreadCount: 2),
            for: inboxPath
        )
        await client.setStub(.failure(.offline), for: readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        _ = try await repository.fetchNotifications()
        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }

        await client.setStub(.success(Data("{}".utf8)), for: readAllPath)
        try await client.setStub(
            NotificationsResponse(
                notifications: mondayItems + [item("x1", createdAt: "")],
                unreadCount: 3
            ),
            for: inboxPath
        )
        _ = try await repository.fetchNotifications()

        let posts = await client.recordedEndpoints.filter { $0.path == readAllPath }.count
        #expect(posts == 1)
    }

    @Test("a claim the server already satisfied is settled without another POST")
    func satisfiedClaimCostsNothing() async throws {
        let suiteName = "test-inbox-claim-scope-satisfied"
        let defaults = makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: mondayItems, unreadCount: 2),
            for: inboxPath
        )
        await client.setStub(.failure(.offline), for: readAllPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        _ = try await repository.fetchNotifications()
        await #expect(throws: (any Error).self) {
            try await repository.markAllRead()
        }

        // Another device marked them read in the meantime.
        await client.setStub(.success(Data("{}".utf8)), for: readAllPath)
        try await client.setStub(
            NotificationsResponse(
                notifications: mondayItems.map {
                    item($0.notificationId, createdAt: $0.createdAt, isRead: true)
                },
                unreadCount: 0
            ),
            for: inboxPath
        )
        _ = try await repository.fetchNotifications()

        let posts = await client.recordedEndpoints.filter { $0.path == readAllPath }.count
        #expect(posts == 1)
        let state = await repository.markAllReadClaimState()
        #expect(state == .none)
    }
}

// MARK: - What the inbox screen tells the user

@Suite("NotificationInboxModel — owed mark-all-read")
struct NotificationInboxModelClaimTests {

    private let items: [AppNotification] = mondayItems

    @Test("a retained mark-all-read is announced as saved, not reported as a failure")
    @MainActor
    func retainedClaimIsAnnounced() async {
        let repo = FakeNotificationInboxRepository(notifications: items, unreadCount: 2)
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()

        repo.shouldThrow = true
        repo.stubbedClaimState = .retained
        await model.markAllRead()

        // Server truth: still unread. App truth: the mutation is owed.
        #expect(model.unreadCount == 2)
        #expect(model.markAllReadClaim == .retained)
        // Reporting a plain failure here would contradict the replay.
        #expect(model.error == nil)
    }

    @Test("a failure that retains nothing is still reported as a failure")
    @MainActor
    func nonRetainedFailureStillErrors() async {
        let repo = FakeNotificationInboxRepository(notifications: items, unreadCount: 2)
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()

        repo.shouldThrow = true
        repo.stubbedClaimState = .none
        await model.markAllRead()

        #expect(model.unreadCount == 2)
        #expect(model.markAllReadClaim == .none)
        #expect(model.error != nil)
    }

    @Test("the user can cancel the owed mark-all-read")
    @MainActor
    func userCanCancelOwedMutation() async {
        let repo = FakeNotificationInboxRepository(notifications: items, unreadCount: 2)
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        repo.shouldThrow = true
        repo.stubbedClaimState = .retained
        await model.markAllRead()
        #expect(model.markAllReadClaim == .retained)

        await model.cancelMarkAllRead()
        #expect(repo.discardClaimCallCount == 1)
        #expect(model.markAllReadClaim == .none)
    }

    @Test("a dropped mark-all-read surfaces on the next fetch instead of vanishing")
    @MainActor
    func droppedClaimSurfacesOnFetch() async {
        let repo = FakeNotificationInboxRepository(notifications: items, unreadCount: 2)
        repo.stubbedClaimState = .supersededByNewerNotifications
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()

        #expect(model.markAllReadClaim == .supersededByNewerNotifications)

        await model.dismissMarkAllReadNotice()
        #expect(repo.acknowledgeResolutionCallCount == 1)
        #expect(model.markAllReadClaim == .none)
    }

    @Test("a successful mark-all-read leaves nothing owed")
    @MainActor
    func successClearsClaim() async {
        let repo = FakeNotificationInboxRepository(notifications: items, unreadCount: 2)
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        await model.markAllRead()

        #expect(model.markAllReadClaim == .none)
        #expect(model.unreadCount == 0)
    }
}
