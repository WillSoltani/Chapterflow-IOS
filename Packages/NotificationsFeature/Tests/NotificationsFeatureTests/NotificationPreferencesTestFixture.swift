@testable import NotificationsFeature

/// A test-only preference value with the values the scheduler and coordinator
/// tests were written against: the removed client defaults of base `cb1daad`'s
/// `NotificationPreferences.default` (push and email on, reading reminder on at
/// 20:00, streak/review/badge on, weekly digest off, quiet hours off with
/// 22:00-08:00 stored). Production never constructs it: production values come
/// from the server through the absent-key table (`NotificationPreferences.AbsentKey`).
extension NotificationPreferences {
    static func fixture(
        channels: Channels = Channels(push: true, email: true),
        readingReminderEnabled: Bool = true,
        reminderTimeLocal: String = "20:00",
        streakReminderEnabled: Bool = true,
        reviewReminderEnabled: Bool = true,
        badgeCelebrationEnabled: Bool = true,
        weeklyDigestEnabled: Bool = false,
        quietHoursEnabled: Bool = false,
        quietHoursStart: String? = "22:00",
        quietHoursEnd: String? = "08:00",
        reminderTimezone: String = "UTC",
        marketingPush: Bool = false
    ) -> NotificationPreferences {
        NotificationPreferences(
            channels: channels,
            readingReminderEnabled: readingReminderEnabled,
            reminderTimeLocal: reminderTimeLocal,
            reminderTimezone: reminderTimezone,
            streakReminderEnabled: streakReminderEnabled,
            reviewReminderEnabled: reviewReminderEnabled,
            badgeCelebrationEnabled: badgeCelebrationEnabled,
            weeklyDigestEnabled: weeklyDigestEnabled,
            quietHoursEnabled: quietHoursEnabled,
            quietHoursStart: quietHoursStart,
            quietHoursEnd: quietHoursEnd,
            marketingPush: marketingPush
        )
    }

    static let fixtureDefault = fixture()
}
