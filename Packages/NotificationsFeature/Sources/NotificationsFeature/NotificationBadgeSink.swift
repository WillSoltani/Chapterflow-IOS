import Foundation
import UserNotifications

// MARK: - NotificationBadgeSink

/// Where the app icon badge is written (CL-039).
///
/// Platform-neutral so the rules for WHEN the badge changes run under host
/// `swift test`: ``NotificationInboxModel`` writes the server's `unreadCount`
/// after an answer the server gave in this attempt, and 0 after a mark-all-read
/// the server acknowledged. A cached fallback, a failed fetch and an
/// unacknowledged mark-all-read never write. Session-end zeroing goes through the
/// same sink.
public protocol NotificationBadgeSink: Sendable {
    func setBadgeCount(_ count: Int) async
}

/// Writes nothing. The default for previews and for tests that do not observe
/// the badge; production passes ``AppIconBadge/system``.
public struct DiscardingBadgeSink: NotificationBadgeSink {
    public init() {}
    public func setBadgeCount(_ count: Int) async {}
}

// MARK: - System writer

/// Writes the app icon badge through `UNUserNotificationCenter.setBadgeCount`,
/// and only while the user allows badges: without `.badge` authorization it
/// writes nothing (`setBadgeCount` would fail, and the icon shows no badge
/// anyway).
///
/// Writes are ordered by intent: a write that is overtaken while it checks
/// permission (for example a fetch's count overtaken by the session-end zero) is
/// dropped, so a slower, older write can never land after a newer one.
public actor SystemBadgeSink: NotificationBadgeSink {
    public typealias CanBadge = @Sendable () async -> Bool
    public typealias Write = @Sendable (Int) async -> Void

    private let canBadge: CanBadge
    private let write: Write
    private var latest: UInt64 = 0

    public init(canBadge: @escaping CanBadge, write: @escaping Write) {
        self.canBadge = canBadge
        self.write = write
    }

    public func setBadgeCount(_ count: Int) async {
        latest &+= 1
        let ticket = latest
        guard await canBadge(), ticket == latest else { return }
        await write(max(0, count))
    }

    /// The live writer. `UNUserNotificationCenter.current()` is resolved per
    /// write, never at construction, so building the session graph touches no
    /// system service.
    public static func userNotifications() -> SystemBadgeSink {
        SystemBadgeSink(
            canBadge: {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                return settings.badgeSetting == .enabled
            },
            write: { count in
                try? await UNUserNotificationCenter.current().setBadgeCount(count)
            }
        )
    }
}

// MARK: - Production choice

public enum AppIconBadge {
    /// The badge writer production composes into each account's session: the
    /// system writer on iOS. Host builds (package tests on macOS, which have no
    /// app bundle for `UNUserNotificationCenter`) get a writer that writes
    /// nothing.
    public static var system: any NotificationBadgeSink {
        #if os(iOS)
        SystemBadgeSink.userNotifications()
        #else
        DiscardingBadgeSink()
        #endif
    }
}
