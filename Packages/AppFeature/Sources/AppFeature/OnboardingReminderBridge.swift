import Foundation
import NotificationsFeature
import OnboardingFeature

// MARK: - OnboardingReminderBridge

/// Writes the daily-reminder answer collected during onboarding into the
/// account's reading-reminder preference (WP-ONB-02, AGENTS §3).
///
/// `OnboardingFeature` owns the question; `NotificationsFeature` owns the
/// preference: this bridge sets `readingReminderTime` / `readingReminderEnabled`
/// on `NotificationSettingsModel`, which persists a pending snapshot, syncs it to
/// the server, and shows it on the Notification Settings screen. That is the one
/// place the two packages meet, so neither has to import the other.
///
/// ### What this does *not* yet do (honest limitation)
///
/// `LocalNotificationScheduler.scheduleReadingReminder` is what would turn those
/// two fields into the daily `UNCalendarNotificationTrigger`, but it is reachable
/// only through `LocalNotificationScheduler.reschedule(input:)`, and that method
/// has **no production caller** — the P9.3 wiring note at the top of
/// `NotificationsFeature.swift` is still an instruction, not executed code. So the
/// answer collected here reaches a durable, server-synced, user-visible
/// preference, and nothing on any current code path schedules a notification from
/// it. Closing that gap means calling `reschedule(input:)` from `AppModel` with a
/// real `LocalSchedulerInput` (prefs + FSRS cards + commitments + `readToday`),
/// which is `NotificationsFeature`/`AppModel` work, not an onboarding change.
/// Until then the onboarding copy must not promise a delivery — see
/// `NotificationsStepView`.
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
