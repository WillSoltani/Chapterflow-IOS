import Foundation
import Observation
import CoreKit
import Models

// MARK: - NotificationInboxModel

/// Where the rows on screen came from.
public enum NotificationInboxRowsOrigin: Sendable, Equatable {
    /// The server answered the latest refresh with them.
    case fresh
    /// The latest refresh failed; these rows are an earlier answer (this
    /// screen's, or the account's stored first page).
    case cached
}

/// Something about the list's paging the user should be told.
public enum NotificationInboxPaginationNotice: Sendable, Equatable {
    /// The server refused the saved place in the list (400 `invalid_cursor`), so
    /// the list was reloaded from the newest notifications.
    case restartedFromFirstPage
}

/// Observable model for the in-app notification inbox.
///
/// Owns the rows on screen, the server-reported unread count, paging, and
/// loading/error state. A refresh that fails keeps the rows on screen and says
/// why (``refreshFailure``); ``unreadCount`` and the app icon badge change only
/// on an answer the server gave in this attempt (CL-165, CL-039).
@Observable
@MainActor
public final class NotificationInboxModel {

    // MARK: - Published state

    /// The current inbox list, newest first, every page loaded so far.
    public private(set) var notifications: [AppNotification] = []

    /// The `unreadCount` of the server's latest answer, and 0 once the server
    /// acknowledged a mark-all-read. Never taken from stored rows.
    public private(set) var unreadCount: Int = 0

    /// True while the first page is being fetched.
    public private(set) var isLoading: Bool = false

    /// Set when nothing can be shown: the fetch failed and no rows exist, or a
    /// mark-all-read failed and nothing is owed.
    public private(set) var error: AppError?

    /// Whether the rows on screen came from the latest refresh. `nil` while
    /// there are none.
    public private(set) var rowsOrigin: NotificationInboxRowsOrigin?

    /// Why the latest refresh failed while rows stayed on screen; `nil` after a
    /// fresh answer.
    public private(set) var refreshFailure: NotificationInboxFailure?

    /// True only when the latest refresh failed with `AppError.offline`.
    public var isOffline: Bool { refreshFailure == .offline }

    /// True when the server said more rows follow and named the page that holds
    /// them. Only a fresh answer sets it.
    public private(set) var hasMore: Bool = false

    /// True while the next page is being fetched.
    public private(set) var isLoadingMore: Bool = false

    /// Why the last Load More failed; the rows on screen are unchanged.
    public private(set) var loadMoreFailure: NotificationInboxFailure?

    /// A paging event the screen should announce.
    public private(set) var paginationNotice: NotificationInboxPaginationNotice?

    /// True while a mark-all-read waits for the server's acknowledgement.
    public private(set) var isMarkingAllRead: Bool = false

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
    private let badgeSink: any NotificationBadgeSink
    private var lifecycleGeneration = 0
    /// Bumped by every first-page load, so a Load More answer for an older list
    /// is never appended to a newer one.
    private var listGeneration = 0
    private var nextCursor: String?

    // MARK: - Init

    public init(
        repository: any NotificationInboxRepository,
        badgeSink: any NotificationBadgeSink = DiscardingBadgeSink()
    ) {
        self.repository = repository
        self.badgeSink = badgeSink
    }

    // MARK: - Actions

    /// Fetches the first page. On failure the rows on screen stay, marked as
    /// not from this attempt, with the failure's class.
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

        await loadFirstPage(generation: generation)
        // The fetch may have settled an owed mark-all-read (delivered, dropped
        // as superseded, or given up on). Re-read it so the screen reports the
        // same thing the repository decided.
        let claim = await repository.markAllReadClaimState()
        guard lifecycleGeneration == generation, !Task.isCancelled else { return }
        markAllReadClaim = claim
    }

    /// Appends the next page, skipping rows already on screen. Does nothing
    /// unless the server said more rows follow.
    public func loadMore() async {
        guard hasMore, let cursor = nextCursor, !isLoadingMore, !isLoading else { return }
        let generation = lifecycleGeneration
        let list = listGeneration
        isLoadingMore = true
        loadMoreFailure = nil
        defer {
            if lifecycleGeneration == generation {
                isLoadingMore = false
            }
        }

        do {
            let page = try await repository.fetchNotifications(cursor: cursor)
            guard lifecycleGeneration == generation, listGeneration == list, !Task.isCancelled else { return }
            let onScreen = Set(notifications.map(\.notificationId))
            notifications += page.response.notifications.filter { !onScreen.contains($0.notificationId) }
            adoptPaging(of: page.response)
            await adoptServerCount(page.response.unreadCount, generation: generation)
        } catch {
            guard lifecycleGeneration == generation, listGeneration == list, !Task.isCancelled else { return }
            if Self.isInvalidCursor(error) {
                // The saved place is gone: start over from the newest rows, and say so.
                paginationNotice = .restartedFromFirstPage
                isLoadingMore = false
                await fetch()
            } else {
                loadMoreFailure = NotificationInboxFailure(error)
            }
        }
    }

    /// Clears ``paginationNotice`` once the user has seen it.
    public func dismissPaginationNotice() {
        paginationNotice = nil
    }

    /// Marks everything read once the server acknowledges it; until then the
    /// rows and the count stay as the server last said. A failure says whether
    /// the mutation is still owed.
    public func markAllRead() async {
        guard unreadCount > 0, !isMarkingAllRead else { return }
        let generation = lifecycleGeneration
        isMarkingAllRead = true
        defer {
            if lifecycleGeneration == generation {
                isMarkingAllRead = false
            }
        }

        do {
            try await repository.markAllRead()
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            notifications = notifications.map(Self.markedRead)
            markAllReadClaim = .none
            await adoptServerCount(0, generation: generation)
        } catch let appError as AppError {
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            await reportFailedMarkAllRead(appError, generation: generation)
        } catch {
            // Cancelled before anything was retained or sent (the session's work
            // permit closed): the screen is going away with its account.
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
    /// A session end (`quiesce()` and `invalidate()`, invariant 13): clears the
    /// account's rows like ``cancelAndReset()`` and sets the app icon badge to 0,
    /// so no count of this account's reaches the next one. Local only.
    public func endSession() async {
        cancelAndReset()
        await badgeSink.setBadgeCount(0)
    }

    public func cancelAndReset() {
        lifecycleGeneration &+= 1
        listGeneration &+= 1
        notifications = []
        unreadCount = 0
        isLoading = false
        error = nil
        rowsOrigin = nil
        refreshFailure = nil
        hasMore = false
        nextCursor = nil
        isLoadingMore = false
        loadMoreFailure = nil
        paginationNotice = nil
        isMarkingAllRead = false
        // The durable claim stays with its own account scope; only this screen's
        // view of it is cleared.
        markAllReadClaim = .none
    }

    // MARK: - First page

    private func loadFirstPage(generation: Int) async {
        do {
            let page = try await repository.fetchNotifications()
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            switch page.origin {
            case .server:
                listGeneration &+= 1
                notifications = page.response.notifications
                rowsOrigin = .fresh
                refreshFailure = nil
                loadMoreFailure = nil
                adoptPaging(of: page.response)
                await adoptServerCount(page.response.unreadCount, generation: generation)
            case .cache(let failure):
                if notifications.isEmpty {
                    // The account's stored first page: shown, but not a place
                    // to page from and not a count.
                    listGeneration &+= 1
                    notifications = page.response.notifications
                    hasMore = false
                    nextCursor = nil
                }
                markRefreshFailed(failure)
            }
        } catch let appError as AppError {
            guard lifecycleGeneration == generation, !Task.isCancelled else { return }
            if notifications.isEmpty {
                error = appError
            } else {
                markRefreshFailed(NotificationInboxFailure(appError))
            }
        } catch {
            // Only cancellation is not an `AppError` here (the task, or the
            // session's work permit closing): nothing is left to report to.
        }
    }

    private func markRefreshFailed(_ failure: NotificationInboxFailure) {
        rowsOrigin = notifications.isEmpty ? nil : .cached
        refreshFailure = failure
    }

    private func adoptPaging(of response: NotificationsResponse) {
        nextCursor = response.nextCursor
        // A page is reachable only through the cursor that names it.
        hasMore = response.hasMore && response.nextCursor != nil
    }

    /// Adopts a count the server answered in this attempt, on screen and on
    /// the app icon.
    private func adoptServerCount(_ count: Int, generation: Int) async {
        unreadCount = count
        guard lifecycleGeneration == generation else { return }
        await badgeSink.setBadgeCount(count)
    }

    private static func isInvalidCursor(_ error: any Error) -> Bool {
        guard case AppError.invalidInput(_, let envelope?) = error else { return false }
        return envelope.code == "invalid_cursor"
    }

    private static func markedRead(_ notification: AppNotification) -> AppNotification {
        AppNotification(
            notificationId: notification.notificationId,
            type: notification.type,
            title: notification.title,
            body: notification.body,
            isRead: true,
            createdAt: notification.createdAt,
            deepLink: notification.deepLink
        )
    }

    // MARK: - Failure reporting

    /// Reports the mutation's real fate: retained work is announced as retained,
    /// and only a dead end is reported as a plain failure. Nothing on screen was
    /// changed before the server answered, so there is nothing to roll back.
    private func reportFailedMarkAllRead(_ appError: AppError, generation: Int) async {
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
