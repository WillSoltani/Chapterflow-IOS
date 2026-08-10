import Foundation
import NotificationsFeature
import OnboardingFeature

// MARK: - OnboardingReminderBridge

/// Delivers the daily-reminder time collected during onboarding to the component
/// that actually schedules the notification (WP-ONB-02, AGENTS §3 — no unwired
/// control).
///
/// `OnboardingFeature` owns the question; `NotificationsFeature` owns the answer's
/// consumer: `NotificationSettingsModel.preferences.readingReminderTime` is what
/// `LocalNotificationScheduler` turns into the daily reading reminder's
/// `UNCalendarNotificationTrigger`. This bridge is the only place the two meet,
/// so neither package has to import the other.
///
/// `onAppear()` is awaited first because `update(_:)` is a no-op until the
/// preference block has loaded — without it, a reminder chosen during a first run
/// would be silently dropped. Durability of the write itself belongs to
/// `NotificationSettingsModel`, which persists the pending snapshot before it
/// attempts the server call.
@MainActor
final class OnboardingReminderBridge: OnboardingReminderSink {
    private let settings: NotificationSettingsModel

    init(settings: NotificationSettingsModel) {
        self.settings = settings
    }

    func applyOnboardingReminder(hour: Int, minute: Int, enabled: Bool) async {
        await settings.onAppear()
        settings.update { preferences in
            preferences.readingReminderTime = onboardingReminderTimeString(
                hour: hour,
                minute: minute
            )
            preferences.readingReminderEnabled = enabled
        }
    }
}
