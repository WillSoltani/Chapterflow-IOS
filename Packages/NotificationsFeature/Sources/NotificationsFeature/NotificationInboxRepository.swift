import Foundation
import CoreKit
import Models
import Networking

// MARK: - Protocol

public protocol NotificationInboxRepository: Sendable {
    func fetchNotifications() async throws -> NotificationsResponse
    func markAllRead() async throws
}

// MARK: - Cache

/// UserDefaults-backed cache for the notification inbox.
/// Renders last-fetched data when the device is offline.
public struct NotificationInboxCache: @unchecked Sendable {
    private let defaults: UserDefaults
    private let defaultsKey: String
    private let pendingReadAllKey: String

    public init(storageNamespace: String, defaults: UserDefaults = .standard) {
        precondition(!storageNamespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        self.defaults = defaults
        self.defaultsKey = "cf.notifications.inbox.v2.\(storageNamespace)"
        self.pendingReadAllKey = "cf.notifications.read-all.pending.v1.\(storageNamespace)"
    }

    func store(_ response: NotificationsResponse) {
        guard let data = try? JSONEncoder().encode(response) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    func load() -> NotificationsResponse? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(NotificationsResponse.self, from: data)
    }

    // MARK: - Retained mark-all-read

    /// Retains a mark-all-read the user has asked for but the server has not yet
    /// acknowledged. Reuses the existing claim's id so a replay is the same
    /// logical mutation rather than a new one; `read-all` is itself idempotent
    /// server-side (`notifications/read-all`), so a duplicate delivery is safe.
    @discardableResult
    func retainPendingMarkAllRead() -> String {
        if let existing = defaults.string(forKey: pendingReadAllKey), !existing.isEmpty {
            return existing
        }
        let mutationId = UUID().uuidString
        defaults.set(mutationId, forKey: pendingReadAllKey)
        return mutationId
    }

    func pendingMarkAllRead() -> String? {
        guard let value = defaults.string(forKey: pendingReadAllKey), !value.isEmpty else {
            return nil
        }
        return value
    }

    func clearPendingMarkAllRead(ifMatching mutationId: String) {
        guard defaults.string(forKey: pendingReadAllKey) == mutationId else { return }
        defaults.removeObject(forKey: pendingReadAllKey)
    }
}

// MARK: - Live

public struct LiveNotificationInboxRepository: NotificationInboxRepository {
    private let apiClient: any APIClientProtocol
    private let cache: NotificationInboxCache
    private let workPermit: SessionWorkPermit
    private let log = AppLog(category: .notifications)

    public init(
        apiClient: any APIClientProtocol,
        storageNamespace: String,
        defaults: UserDefaults = .standard,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) {
        self.apiClient = apiClient
        self.cache = NotificationInboxCache(storageNamespace: storageNamespace, defaults: defaults)
        self.workPermit = workPermit
    }

    public func fetchNotifications() async throws -> NotificationsResponse {
        let ticket = try workPermit.begin()
        // Deliver any retained mark-all-read before reading server state, so a
        // refresh can never report unread items the user already cleared and a
        // mutation interrupted by offline/kill is not silently dropped.
        await drainPendingMarkAllRead(ticket: ticket)
        try workPermit.validate(ticket)
        do {
            let response: NotificationsResponse = try await apiClient.send(Endpoints.getNotifications())
            try workPermit.commit(ticket) {
                cache.store(response)
            }
            log.info("Fetched \(response.notifications.count) notifications, \(response.unreadCount) unread")
            return response
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let cached = cache.load() {
                log.info("Network error — returning cached inbox")
                return cached
            }
            throw error
        }
    }

    public func markAllRead() async throws {
        // Re-validate the session before posting so this account's write is
        // never attributed to a later one, and never sent after sign-out.
        let ticket = try workPermit.begin()
        // Retain the claim before transport: an offline failure or a kill must
        // leave durable work to resume, not a dropped user action.
        let mutationId = cache.retainPendingMarkAllRead()
        do {
            try await postMarkAllRead()
        } catch {
            log.error("Mark-all-read was not confirmed — retained for retry")
            throw error
        }
        try workPermit.commit(ticket) {
            cache.clearPendingMarkAllRead(ifMatching: mutationId)
        }
        log.info("All notifications marked as read")
    }

    /// Best-effort replay of a retained mark-all-read. A still-failing attempt
    /// keeps the claim; it never surfaces as a fetch failure.
    private func drainPendingMarkAllRead(ticket: UInt64) async {
        guard let mutationId = cache.pendingMarkAllRead() else { return }
        do {
            // The replay is still this account's write: prove the session is the
            // same one before transporting it and again before clearing it.
            try workPermit.validate(ticket)
            try await postMarkAllRead()
            try workPermit.commit(ticket) {
                cache.clearPendingMarkAllRead(ifMatching: mutationId)
            }
            log.info("Retained mark-all-read delivered")
        } catch {
            log.info("Retained mark-all-read still pending")
        }
    }

    private func postMarkAllRead() async throws {
        // Server returns 200 with an empty or minimal body; we discard it.
        struct IgnoredBody: Decodable, Sendable {}
        let _: IgnoredBody = try await apiClient.send(Endpoints.postMarkAllNotificationsRead())
    }
}

// MARK: - Fake (tests + previews)

public final class FakeNotificationInboxRepository: NotificationInboxRepository, @unchecked Sendable {
    public var stubbedNotifications: [AppNotification]
    public var stubbedUnreadCount: Int
    public private(set) var markAllReadCallCount = 0
    public var shouldThrow: Bool = false

    public init(notifications: [AppNotification] = [], unreadCount: Int = 0) {
        self.stubbedNotifications = notifications
        self.stubbedUnreadCount = unreadCount
    }

    public func fetchNotifications() async throws -> NotificationsResponse {
        if shouldThrow { throw AppError.offline }
        return NotificationsResponse(notifications: stubbedNotifications, unreadCount: stubbedUnreadCount)
    }

    public func markAllRead() async throws {
        if shouldThrow { throw AppError.offline }
        markAllReadCallCount += 1
        stubbedNotifications = stubbedNotifications.map {
            AppNotification(
                notificationId: $0.notificationId,
                type: $0.type,
                title: $0.title,
                body: $0.body,
                isRead: true,
                createdAt: $0.createdAt,
                deepLink: $0.deepLink
            )
        }
        stubbedUnreadCount = 0
    }
}
