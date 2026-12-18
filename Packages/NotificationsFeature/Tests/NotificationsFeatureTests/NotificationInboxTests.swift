import Testing
import Foundation
@testable import NotificationsFeature
import CoreKit
import Models
import Networking

@Suite("NotificationInboxCache — account isolation", .serialized)
struct NotificationInboxCacheIsolationTests {
    private static let legacyKey = "cf.notifications.inbox"

    private func response(id: String) -> NotificationsResponse {
        NotificationsResponse(
            notifications: [
                AppNotification(
                    notificationId: id,
                    type: .reviewDue,
                    title: "Review",
                    body: "Ready",
                    isRead: false,
                    createdAt: "2026-07-15T12:00:00Z"
                ),
            ],
            unreadCount: 1
        )
    }

    @Test("account A and B caches never share inbox data")
    func accountCachesAreIsolated() throws {
        let suiteName = "test-inbox-account-isolation"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let cacheA = NotificationInboxCache(storageNamespace: "account-a", defaults: defaults)
        let cacheB = NotificationInboxCache(storageNamespace: "account-b", defaults: defaults)

        cacheA.store(response(id: "a-notification"))
        #expect(cacheA.load()?.notifications.first?.notificationId == "a-notification")
        #expect(cacheB.load() == nil)

        cacheB.store(response(id: "b-notification"))
        #expect(cacheA.load()?.notifications.first?.notificationId == "a-notification")
        #expect(cacheB.load()?.notifications.first?.notificationId == "b-notification")
        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test("legacy global cache is ignored and preserved")
    func legacyCacheIsQuarantined() throws {
        let suiteName = "test-inbox-legacy-isolation"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let legacyData = try JSONEncoder().encode(response(id: "legacy-notification"))
        defaults.set(legacyData, forKey: Self.legacyKey)
        let cache = NotificationInboxCache(storageNamespace: "account-a", defaults: defaults)

        #expect(cache.load() == nil)
        #expect(defaults.data(forKey: Self.legacyKey) == legacyData)
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// MARK: - Decoding tests (RF2)

@Suite("NotificationInbox — decoding")
struct NotificationInboxDecodingTests {

    @Test("Decodes a valid notifications response")
    func decodesValidResponse() throws {
        let json = """
        {
            "notifications": [
                {
                    "notificationId": "n1",
                    "type": "badge_earned",
                    "title": "Badge!",
                    "body": "You earned a badge.",
                    "isRead": false,
                    "createdAt": "2024-01-16T10:00:00.000Z",
                    "deepLink": "chapterflow://profile"
                }
            ],
            "unreadCount": 1
        }
        """
        let data = Data(json.utf8)
        let response = try JSONDecoder().decode(NotificationsResponse.self, from: data)
        #expect(response.notifications.count == 1)
        #expect(response.unreadCount == 1)
        #expect(response.notifications[0].notificationId == "n1")
        #expect(response.notifications[0].type == .badgeEarned)
        #expect(response.notifications[0].isRead == false)
    }

    @Test("RF2: unknown notification type decodes to .unknown instead of crashing")
    func unknownTypeDecodesToUnknown() throws {
        let json = """
        {
            "notifications": [
                {
                    "notificationId": "nx",
                    "type": "future_server_type",
                    "title": "Future event",
                    "body": "Something the client doesn't know about yet.",
                    "isRead": false,
                    "createdAt": "2024-01-16T10:00:00Z",
                    "deepLink": null
                }
            ],
            "unreadCount": 1
        }
        """
        let data = Data(json.utf8)
        let response = try JSONDecoder().decode(NotificationsResponse.self, from: data)
        #expect(response.notifications.count == 1)
        if case .unknown(let raw) = response.notifications[0].type {
            #expect(raw == "future_server_type")
        } else {
            Issue.record("Expected .unknown(\"future_server_type\"), got \(response.notifications[0].type)")
        }
    }

    @Test("RF2: element missing the identity field is dropped; rest survive (decodeLossy)")
    func malformedElementDropped() throws {
        // Post-reconciliation only `notificationId` is required (a missing
        // title defaults to "" — the deployed inbox items can omit display
        // fields). An element with NO identity is still dropped.
        let json = """
        {
            "notifications": [
                {
                    "notificationId": "n1",
                    "type": "review_due",
                    "title": "Valid",
                    "body": "Valid body.",
                    "isRead": true,
                    "createdAt": "2024-01-16T10:00:00Z"
                },
                {
                    "type": "badge_earned",
                    "body": "Missing notificationId — should be dropped.",
                    "isRead": false,
                    "createdAt": "2024-01-16T11:00:00Z"
                }
            ],
            "unreadCount": 1
        }
        """
        let data = Data(json.utf8)
        let response = try JSONDecoder().decode(NotificationsResponse.self, from: data)
        // Only the element with an identity survives.
        #expect(response.notifications.count == 1)
        #expect(response.notifications[0].notificationId == "n1")
    }

    @Test("deployed readAt string/null maps to isRead")
    func readAtMapsToIsRead() throws {
        let json = """
        {
            "notifications": [
                {
                    "notificationId": "n1",
                    "type": "badge_earned",
                    "title": "T",
                    "body": "B",
                    "channel": "inapp",
                    "readAt": null,
                    "createdAt": "2026-07-09T10:00:00Z"
                },
                {
                    "notificationId": "n2",
                    "type": "badge_earned",
                    "title": "T2",
                    "body": "B2",
                    "channel": "inapp",
                    "readAt": "2026-07-09T11:00:00Z",
                    "createdAt": "2026-07-09T10:30:00Z"
                }
            ],
            "unreadCount": 1
        }
        """
        let response = try JSONDecoder().decode(NotificationsResponse.self, from: Data(json.utf8))
        #expect(response.notifications.count == 2)
        #expect(response.notifications.first { $0.notificationId == "n1" }?.isRead == false)
        #expect(response.notifications.first { $0.notificationId == "n2" }?.isRead == true)
    }

    @Test("Decodes ISO-8601 date with and without fractional seconds")
    func decodesISODateVariants() throws {
        let jsonWithFractional = """
        {
            "notifications": [{
                "notificationId": "n1", "type": "review_due",
                "title": "T", "body": "B", "isRead": false,
                "createdAt": "2024-01-16T10:00:00.000Z"
            }],
            "unreadCount": 0
        }
        """
        let jsonWithout = jsonWithFractional.replacingOccurrences(
            of: "2024-01-16T10:00:00.000Z",
            with: "2024-01-16T10:00:00Z"
        )
        let r1 = try JSONDecoder().decode(NotificationsResponse.self, from: Data(jsonWithFractional.utf8))
        let r2 = try JSONDecoder().decode(NotificationsResponse.self, from: Data(jsonWithout.utf8))
        #expect(r1.notifications[0].createdAt == "2024-01-16T10:00:00.000Z")
        #expect(r2.notifications[0].createdAt == "2024-01-16T10:00:00Z")
    }

    @Test("Optional deepLink field is nil when absent")
    func optionalDeepLinkNil() throws {
        let json = """
        {
            "notifications": [{
                "notificationId": "n1", "type": "streak_reminder",
                "title": "T", "body": "B", "isRead": false,
                "createdAt": "2024-01-16T10:00:00Z"
            }],
            "unreadCount": 0
        }
        """
        let response = try JSONDecoder().decode(NotificationsResponse.self, from: Data(json.utf8))
        #expect(response.notifications[0].deepLink == nil)
    }
}

// MARK: - Routing tests

@Suite("NotificationInbox — routing")
struct NotificationInboxRoutingTests {

    @Test("Uses explicit deepLink field when present and valid chapterflow:// URL")
    func usesExplicitDeepLink() {
        let notif = AppNotification(
            notificationId: "n1",
            type: .badgeEarned,
            title: "T",
            body: "B",
            isRead: false,
            createdAt: "2024-01-16T10:00:00Z",
            deepLink: "chapterflow://profile/badges"
        )
        let url = NotificationInboxModel.routingURL(for: notif)
        #expect(url?.absoluteString == "chapterflow://profile/badges")
    }

    @Test("Falls back to type-based URL when deepLink is nil")
    func fallsBackToTypeBased() {
        let notif = AppNotification(
            notificationId: "n2",
            type: .reviewDue,
            title: "T",
            body: "B",
            isRead: false,
            createdAt: "2024-01-16T10:00:00Z",
            deepLink: nil
        )
        let url = NotificationInboxModel.routingURL(for: notif)
        #expect(url?.absoluteString == "chapterflow://review")
    }

    // CL-057: this pinned `chapterflow://engagement`, which names no screen.
    // Re-pinned DELIBERATELY: a type nobody knows stays on the inbox (the
    // server's documented fallback); a known server type opens its own screen.
    @Test("RF2: unknown type stays on the inbox (never crashes, never engagement)")
    func unknownTypeRoutesToEngagement() {
        let notif = AppNotification(
            notificationId: "n3",
            type: .unknown("future_thing"),
            title: "T",
            body: "B",
            isRead: false,
            createdAt: "2024-01-16T10:00:00Z",
            deepLink: nil
        )
        let url = NotificationInboxModel.routingURL(for: notif)
        #expect(url?.absoluteString == "chapterflow://notifications")

        let tierUp = AppNotification(
            notificationId: "n3b",
            type: .unknown("tier_up"),
            title: "T",
            body: "B",
            isRead: false,
            createdAt: "2024-01-16T10:00:00Z",
            deepLink: nil
        )
        #expect(NotificationInboxModel.routingURL(for: tierUp)?.absoluteString == "chapterflow://progress/tier")
    }

    @Test("Ignores deepLink with non-chapterflow scheme")
    func ignoresNonChapterflowScheme() {
        let notif = AppNotification(
            notificationId: "n4",
            type: .badgeEarned,
            title: "T",
            body: "B",
            isRead: false,
            createdAt: "2024-01-16T10:00:00Z",
            deepLink: "https://example.com/profile"
        )
        let url = NotificationInboxModel.routingURL(for: notif)
        // Falls through to type fallback, not the https URL
        #expect(url?.scheme == "chapterflow")
    }
}

// MARK: - Cache origin and failure class (CL-165)

@Suite("NotificationInboxRepository — cached fallback", .serialized)
struct NotificationInboxRepositoryFallbackTests {
    private static let inboxPath = "/book/me/notifications"

    private func makeDefaults(_ suiteName: String) throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func rows(_ ids: [String]) -> [AppNotification] {
        ids.map {
            AppNotification(
                notificationId: $0,
                type: .badgeEarned,
                title: "T",
                body: "B",
                isRead: true,
                createdAt: "2026-09-20T10:00:00Z"
            )
        }
    }

    @Test("a failed fetch returns cached rows marked as cached with the failure")
    func failedFetchIsMarkedCached() async throws {
        let suiteName = "test-inbox-fallback-origin"
        let defaults = try makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: rows(["n2", "n1"]), unreadCount: 0, nextCursor: "c2", hasMore: true),
            for: Self.inboxPath
        )
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )

        let fresh = try await repository.fetchNotifications(cursor: nil)
        #expect(fresh.origin == .server)

        let failures: [(AppError, NotificationInboxFailure)] = [
            (.server(code: "server_error", message: "boom", requestId: "r1"), .couldNotRefresh),
            (.decoding(CocoaError(.coderReadCorrupt)), .couldNotRefresh),
            (.rateLimited(retryAfter: 5), .couldNotRefresh),
            (.offline, .offline),
        ]
        for (error, expected) in failures {
            await client.setStub(.failure(error), for: Self.inboxPath)
            let fallback = try await repository.fetchNotifications(cursor: nil)
            #expect(fallback.origin == .cache(failure: expected))
            #expect(fallback.response.notifications.map(\.notificationId) == ["n2", "n1"])
        }
    }

    @Test("a failed fetch with nothing stored throws its error")
    func failedFetchWithoutCacheThrows() async throws {
        let suiteName = "test-inbox-fallback-empty"
        let defaults = try makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let client = MockAPIClient()
        await client.setStub(.failure(.offline), for: Self.inboxPath)
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )

        await #expect(throws: AppError.self) {
            _ = try await repository.fetchNotifications(cursor: nil)
        }
    }

    @Test("a next page is sent with its cursor, never falls back, and never replaces the stored first page")
    func nextPageNeverFallsBack() async throws {
        let suiteName = "test-inbox-fallback-next-page"
        let defaults = try makeDefaults(suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let client = MockAPIClient()
        try await client.setStub(
            NotificationsResponse(notifications: rows(["n2"]), unreadCount: 0, nextCursor: "c2", hasMore: true),
            for: Self.inboxPath
        )
        let repository = LiveNotificationInboxRepository(
            apiClient: client,
            storageNamespace: "acct-a",
            defaults: defaults
        )
        _ = try await repository.fetchNotifications(cursor: nil)

        try await client.setStub(
            NotificationsResponse(notifications: rows(["n1"]), unreadCount: 0, nextCursor: nil, hasMore: false),
            for: Self.inboxPath
        )
        let second = try await repository.fetchNotifications(cursor: "c2")
        #expect(second.origin == .server)
        #expect(second.response.notifications.map(\.notificationId) == ["n1"])
        let sent = await client.recordedEndpoints.last
        #expect(sent?.query == [URLQueryItem(name: "cursor", value: "c2")])

        // A later page that fails is a failure of that page: the stored first
        // page is not a substitute for it.
        await client.setStub(.failure(.offline), for: Self.inboxPath)
        await #expect(throws: AppError.self) {
            _ = try await repository.fetchNotifications(cursor: "c2")
        }

        // And the stored first page is still the first page.
        let fallback = try await repository.fetchNotifications(cursor: nil)
        #expect(fallback.origin == .cache(failure: .offline))
        #expect(fallback.response.notifications.map(\.notificationId) == ["n2"])
    }
}
