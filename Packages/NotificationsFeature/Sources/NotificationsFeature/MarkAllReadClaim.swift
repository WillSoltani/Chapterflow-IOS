import Foundation
import Models

// MARK: - RetainedMarkAllRead

/// A mark-all-read the user asked for that the backend has not acknowledged,
/// scoped to one account.
///
/// The deployed route (`POST /book/me/notifications/read-all`) is **unscoped**:
/// it marks every currently-unread row read and accepts no cursor. A replay is
/// therefore only safe while the server holds nothing the user had not already
/// seen when they asked, which is what ``cutoff`` records. ``retainedAt`` and
/// ``attempts`` bound how long and how often the claim may cost a request, so a
/// permanently rejected mutation cannot ride along with every inbox load forever.
struct RetainedMarkAllRead: Codable, Sendable, Equatable {
    /// Stable identity, minted once per claim and reused by every replay so the
    /// replay is the same logical mutation. Per account and per claim — never a
    /// shared literal.
    let mutationId: String
    /// The newest notification the user could actually see when they asked.
    let cutoff: Date
    /// When the user last asked. Starts the claim's time budget.
    let retainedAt: Date
    /// Failed delivery attempts so far. Starts at 0 on each user request.
    let attempts: Int

    func recordingAttempt() -> RetainedMarkAllRead {
        RetainedMarkAllRead(
            mutationId: mutationId,
            cutoff: cutoff,
            retainedAt: retainedAt,
            attempts: attempts + 1
        )
    }
}

// MARK: - Terminal outcomes

/// Why a retained mark-all-read was dropped without ever being delivered.
///
/// Persisted, because the app may be killed between the drop and the moment the
/// user can be told: a mutation that silently disappears is indistinguishable
/// from one that was applied.
enum MarkAllReadResolution: String, Codable, Sendable {
    /// Newer notifications arrived, so the unscoped route would have consumed
    /// items the user had never seen.
    case superseded
    /// The server rejected it permanently, or the retry budget ran out.
    case abandoned
}

/// What the app owes — and what it has stopped owing — for mark-all-read.
///
/// `none` means nothing is outstanding. It is never used to mean "unknown".
public enum MarkAllReadClaimState: Sendable, Equatable {
    /// Nothing is owed and there is nothing to tell the user.
    case none
    /// The mutation is retained and will be replayed. Nothing is read yet.
    case retained
    /// Dropped undelivered: notifications arrived that it must not consume.
    case supersededByNewerNotifications
    /// Dropped undelivered: permanently rejected, or out of retry budget.
    case abandoned
}

// MARK: - Budget

/// Bounds on a retained mark-all-read, so an undeliverable claim cannot add a
/// request (or, offline, a full timeout) to every inbox load forever.
enum MarkAllReadClaimBudget {
    /// A claim older than this is abandoned rather than replayed.
    static let timeToLive: TimeInterval = 7 * 24 * 60 * 60
    /// Failed replays allowed before the claim is abandoned.
    static let maxAttempts = 5
}

// MARK: - Date parsing

/// Parses a notification `createdAt`, tolerating ISO-8601 with and without
/// fractional seconds (both shapes are served today).
///
/// Returns `nil` for anything else; callers must treat an unparseable timestamp
/// as unknown rather than as old.
func parseNotificationTimestamp(_ raw: String) -> Date? {
    if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
        return date
    }
    return try? Date.ISO8601FormatStyle().parse(raw)
}

// MARK: - Response helpers

extension NotificationsResponse {

    /// True when the server still holds anything unread.
    var holdsUnreadItems: Bool {
        unreadCount > 0 || notifications.contains { !$0.isRead }
    }

    /// The newest timestamp in this response, used as the scope of a mutation
    /// the user makes while looking at it.
    var newestTimestamp: Date? {
        notifications.compactMap { parseNotificationTimestamp($0.createdAt) }.max()
    }

    /// True when the server holds unread items the claim never covered, so
    /// replaying the unscoped read-all would consume notifications the user has
    /// not seen.
    ///
    /// Deliberately conservative: an unread item whose timestamp cannot be read,
    /// or an `unreadCount` larger than the unread items actually listed, counts
    /// as outside the claim. Unknown is not treated as old.
    func holdsUnreadOutside(cutoff: Date) -> Bool {
        let unread = notifications.filter { !$0.isRead }
        if unreadCount > unread.count { return true }
        return unread.contains { notification in
            guard let created = parseNotificationTimestamp(notification.createdAt) else { return true }
            return created > cutoff
        }
    }

    /// The same response with every item read, for use only after the server has
    /// acknowledged a read-all that covered all of them.
    func markedAllRead() -> NotificationsResponse {
        NotificationsResponse(
            notifications: notifications.map {
                AppNotification(
                    notificationId: $0.notificationId,
                    type: $0.type,
                    title: $0.title,
                    body: $0.body,
                    isRead: true,
                    createdAt: $0.createdAt,
                    deepLink: $0.deepLink
                )
            },
            unreadCount: 0,
            nextCursor: nextCursor,
            hasMore: hasMore
        )
    }
}
