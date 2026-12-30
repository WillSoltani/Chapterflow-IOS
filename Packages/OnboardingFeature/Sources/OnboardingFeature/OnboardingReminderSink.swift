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

// MARK: - Cancellation-independent delivery

/// Hands the reminder answer to `sink` from a task that does **not** inherit the
/// caller's cancellation.
///
/// Every delivery site runs inside a SwiftUI `.task`, and the commit that
/// triggers the delivery is the same commit that tears that task down:
/// confirming a completion sets `AppPreferences.onboardingCompleted`, which
/// dismisses the onboarding cover (`OnboardingFlowView.task`) and flips
/// ``OnboardingReplayTrigger/hasLeftOnboarding`` (`AppRootView.task(id:)`). The
/// production sink is cancellation-sensitive — `NotificationSettingsModel`
/// guards `onAppear()`/`loadIfNeeded` on `!Task.isCancelled` and then `update()`
/// is a silent no-op with `preferences == nil` — so an inherited cancellation
/// would drop the answer. The same commit clears the durable draft, so nothing
/// would ever retry it: the user keeps the default reminder time forever.
///
/// An unstructured `Task` is not cancelled by its creator, so the hand-off
/// outlives the screen that asked for it. The caller still awaits the result, so
/// this is a scoped hand-off rather than a fire-and-forget durable write.
///
/// Delivering *before* the confirming commit was the alternative; it was
/// rejected because the sink, once it has kept the answer on the device, also
/// waits for a network preferences fetch, which would hold the finished
/// onboarding cover on screen for a round trip at the most important moment of
/// the flow.
@MainActor
func deliverOnboardingReminder(
    to sink: any OnboardingReminderSink,
    hour: Int,
    minute: Int,
    enabled: Bool
) async {
    await Task { @MainActor in
        await sink.applyOnboardingReminder(hour: hour, minute: minute, enabled: enabled)
    }.value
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
