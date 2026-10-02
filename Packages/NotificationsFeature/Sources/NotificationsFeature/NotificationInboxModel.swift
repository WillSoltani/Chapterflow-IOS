import Foundation
import Observation
import CoreKit
import Models

// MARK: - NotificationInboxModel

/// Observable model for the in-app notification inbox.
///
/// Owns a list of `AppNotification` items, the server-side unread count, and
/// loading/error state. Supports optimistic mark-all-read and offline rendering
/// from the repository's UserDefaults cache.
@Observable
@MainActor
public final class NotificationInboxModel {

    // MARK: - Published state

    /// The current inbox list, sorted newest-first.
    public private(set) var notifications: [AppNotification] = []

    /// Server-reported unread count; cleared to 0 after mark-all-read.
    public private(set) var unreadCount: Int = 0

    /// True while a network fetch is in flight.
    public private(set) var isLoading: Bool = false

    /// Set when a fetch or mark-all-read fails.
    public private(set) var error: AppError?

    /// True when the inbox is rendered from cache because the network is unavailable.
    public private(set) var isOffline: Bool = false

    /// What the app still owes for mark-all-read, or the terminal outcome the
    /// user has not been told about yet.
    ///
    /// The repository retains an unacknowledged mark-all-read and replays it, so
    /// this screen must say so. Reporting a plain failure while the app plans to
    /// deliver the mutation anyway would tell the user the opposite of what
    /// happens.
    public private(set) var markAllReadClaim: MarkAllReadClaimState = .none

    // MARK: - Private

    private let repository: any NotificationInboxRepository
    private var lifecycleGeneration = 0

    // MARK: - Init

    public init(repository: any NotificationInboxRepository) {
        self.repository = repository
    }

    // MARK: - Actions

    /// Fetches the notification inbox, falling back to cached data on error.
    public func fetch() async {
        guard !isLoading else { return }
        let generation = lifecycleGeneration
        isLoading = true
        error = nil
        defer {
            if lifecycleGeneration == generation {
                isLoading = false
            }
        }

        await load(generation: generation)
        // The fetch may have settled an owed mark-all-read (delivered, dropped
        // as superseded, or given up on). Re-read it so the screen reports the
        // same thing the repository decided.
        let claim = await repository.markAllReadClaimState()
        guard lifecycleGeneration == generation, !Task.isCancelled else { return }
        markAllReadClaim = claim
    }

    private func load(generation: Int) async {
        do {
            let response = try await repository.fetchNotifications()
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            notifications = response.notifications
            unreadCount = response.unreadCount
            isOffline = false
        } catch let appError as AppError {
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            if notifications.isEmpty {
                error = appError
            }
            isOffline = !notifications.isEmpty
        } catch {
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            if notifications.isEmpty {
                self.error = .offline
            }
            isOffline = !notifications.isEmpty
        }
    }

    /// Optimistically marks all notifications as read, then confirms with the server.
    /// Rolls back on failure — and says whether the mutation is still owed.
    public func markAllRead() async {
        guard unreadCount > 0 else { return }
        let generation = lifecycleGeneration

        // Optimistic update
        let previousNotifications = notifications
        let previousUnreadCount = unreadCount
        notifications = notifications.map {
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
        unreadCount = 0

        do {
            try await repository.markAllRead()
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            markAllReadClaim = .none
        } catch let appError as AppError {
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            await reportFailedMarkAllRead(
                appError,
                previousNotifications: previousNotifications,
                previousUnreadCount: previousUnreadCount,
                generation: generation
            )
        } catch {
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            await reportFailedMarkAllRead(
                .offline,
                previousNotifications: previousNotifications,
                previousUnreadCount: previousUnreadCount,
                generation: generation
            )
        }
    }

    /// Replays a retained mark-all-read at the user's request, re-scoping it to
    /// everything currently on screen.
    public func retryMarkAllRead() async {
        await markAllRead()
    }

    /// Cancels the owed mark-all-read, so a mutation the user has decided
    /// against can never land later on an unrelated inbox open.
    public func cancelMarkAllRead() async {
        let generation = lifecycleGeneration
        await repository.discardMarkAllReadClaim()
        guard lifecycleGeneration == generation else { return }
        markAllReadClaim = .none
    }

    /// Acknowledges a mark-all-read that ended without being delivered, once the
    /// user has been shown it.
    public func dismissMarkAllReadNotice() async {
        let generation = lifecycleGeneration
        await repository.acknowledgeMarkAllReadResolution()
        guard lifecycleGeneration == generation else { return }
        markAllReadClaim = .none
    }

    /// Invalidates in-flight results and clears every account-private value.
    public func cancelAndReset() {
        lifecycleGeneration &+= 1
        notifications = []
        unreadCount = 0
        isLoading = false
        error = nil
        isOffline = false
        // The durable claim stays with its own account scope; only this screen's
        // view of it is cleared.
        markAllReadClaim = .none
    }

    // MARK: - Failure reporting

    /// Restores server truth (the items are still unread) and reports the
    /// mutation's real fate: retained work is announced as retained, and only a
    /// dead end is reported as a plain failure.
    private func reportFailedMarkAllRead(
        _ appError: AppError,
        previousNotifications: [AppNotification],
        previousUnreadCount: Int,
        generation: Int
    ) async {
        notifications = previousNotifications
        unreadCount = previousUnreadCount

        let claim = await repository.markAllReadClaimState()
        guard lifecycleGeneration == generation, !Task.isCancelled else { return }
        markAllReadClaim = claim
        error = claim == .retained ? nil : appError
    }

    // MARK: - Deep-link routing

    /// Returns the deep-link URL for a notification row tap.
    ///
    /// Prefers the server-supplied `deepLink` field. Falls back to a type-based
    /// default so unknown kinds still navigate somewhere sensible (RF2).
    /// `nonisolated` because this is pure computation with no actor state access.
    public nonisolated static func routingURL(for notification: AppNotification) -> URL? {
        if let raw = notification.deepLink,
           let url = URL(string: raw),
           url.scheme?.lowercased() == "chapterflow" {
            return url
        }
        return fallbackURL(for: notification.type)
    }

    /// The type's own screen, never `chapterflow://engagement` (CL-057): a kind
    /// this enum does not name is routed by the push vocabulary's per-type
    /// table (`tier_up` → Tier, …), and a type nobody knows stays on the inbox,
    /// the server's documented fallback (`PUSH-CONTRACT.md` §4).
    private nonisolated static func fallbackURL(for kind: NotificationKind) -> URL? {
        switch kind {
        case .quizUnlocked:   return URL(string: "chapterflow://library")
        case .streakReminder: return URL(string: "chapterflow://progress/streak")
        case .badgeEarned:    return URL(string: "chapterflow://progress/achievements")
        case .reviewDue:      return URL(string: "chapterflow://review")
        case .unknown(let raw): return PushNotificationHandler.defaultURL(forTypeRaw: raw)
        }
    }
}
