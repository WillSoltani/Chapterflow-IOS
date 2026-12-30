import Foundation
import NotificationsFeature
import OnboardingFeature

// MARK: - OnboardingReminderBridge

/// Writes the daily-reminder answer collected during onboarding into the
/// account's reading-reminder preference (WP-ONB-02, AGENTS §3).
///
/// `OnboardingFeature` owns the question; `NotificationsFeature` owns the
/// preference: this bridge sets `reminderTimeLocal` / `readingReminderEnabled`
/// on `NotificationSettingsModel`, which persists a pending snapshot, syncs it to
/// the server, and shows it on the Notification Settings screen. That is the one
/// place the two packages meet, so neither has to import the other.
///
/// ### How the answer becomes a reminder
///
/// The session's local-reminder owner (`SessionNotifications`) observes this
/// model's `preferences`, so the change this bridge makes reschedules the daily
/// reading reminder on this device at once (CL-041) — with notification
/// permission; without it nothing is scheduled and Notification Settings says
/// reminders need permission. The onboarding step itself still promises no
/// delivery (`NotificationsStepView`, owned by W6-ONBOARDING-TERMS).
///
/// The answer is applied before anything is awaited: onboarding has already
/// cleared its own record of it. With the server's values loaded it is an
/// ordinary change laid over them. While they are unknown (loading, offline, a
/// 5xx) `NotificationSettingsModel.applyReadingReminderAnswer` retains its keys
/// in the account's store and sends them after the next successful load, which
/// `onAppear()` starts here and the session owner starts on every foreground.
///
/// An accepted answer (`enabled`: the reader said yes and iOS allowed it) also
/// turns the account's push switch on; the model owns that rule.
@MainActor
final class OnboardingReminderBridge: OnboardingReminderSink {
    private let settings: NotificationSettingsModel

    init(settings: NotificationSettingsModel) {
        self.settings = settings
    }

    func applyOnboardingReminder(hour: Int, minute: Int, enabled: Bool) async {
        settings.applyReadingReminderAnswer(
            reminderTimeLocal: onboardingReminderTimeString(hour: hour, minute: minute),
            enabled: enabled
        )
        await settings.onAppear()
    }
}
