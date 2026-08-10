import Foundation

// MARK: - OnboardingReminderSink

/// The consumer of the daily-reminder time collected during onboarding.
///
/// Onboarding asks the user *when* they want their daily nudge. That answer only
/// means something if it reaches the component that actually schedules the
/// notification. In production the sink is `NotificationSettingsModel`, whose
/// preference block feeds `LocalNotificationScheduler`'s
/// `UNCalendarNotificationTrigger` for the daily reading reminder; the seam is
/// declared here so `OnboardingFeature` does not import `NotificationsFeature`.
@MainActor
public protocol OnboardingReminderSink: AnyObject {
    /// Applies the user's chosen daily reminder time.
    ///
    /// - Parameters:
    ///   - hour: 0...23, local time.
    ///   - minute: 0...59, local time.
    ///   - enabled: whether the user accepted the daily reminder at all.
    func applyOnboardingReminder(hour: Int, minute: Int, enabled: Bool) async
}

// MARK: - Formatting

/// Formats an hour/minute pair as the server's canonical 24-hour `"HH:mm"` string.
///
/// Out-of-range components are clamped rather than rejected, so a malformed
/// resumed draft can never produce an unparseable reminder time.
public func onboardingReminderTimeString(hour: Int, minute: Int) -> String {
    let safeHour = min(max(hour, 0), 23)
    let safeMinute = min(max(minute, 0), 59)
    return String(format: "%02d:%02d", safeHour, safeMinute)
}

// MARK: - Test/preview sink

/// Records the reminder values handed to it. Used by previews and tests.
@MainActor
public final class RecordingOnboardingReminderSink: OnboardingReminderSink {
    public private(set) var appliedHour: Int?
    public private(set) var appliedMinute: Int?
    public private(set) var appliedEnabled: Bool?
    public private(set) var applyCount = 0

    public init() {}

    public func applyOnboardingReminder(hour: Int, minute: Int, enabled: Bool) async {
        appliedHour = hour
        appliedMinute = minute
        appliedEnabled = enabled
        applyCount += 1
    }
}
