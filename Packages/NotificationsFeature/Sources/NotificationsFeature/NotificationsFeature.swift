// NotificationsFeature — what production executes (W5-NOTIFY-PUSH; docs/ios/PUSH-CONTRACT.md).
//
// Permission. Onboarding's `NotificationPromptCoordinator` (OnboardingFeature) owns
// the one system prompt. This package reads permission through
// `NotificationAuthorizer.currentStatus()`; Notification Settings shows it and links
// to iOS Settings when it is denied.
//
// One owner per signed-in account. `SessionNotifications` (AppFeature, built by
// `SessionPrivateGraph`) holds the account's `APNSRegistrationManager`,
// `NotificationSettingsModel` and `NotificationInboxModel`, and is the only code
// that schedules a local notification, through its own `LocalNotificationScheduler`
// (no `CoordinatorGate`). It reschedules on activation, on every foreground, after
// every change of the model's preferences (the onboarding reminder answer included)
// and when a commitment changes; it installs `PushRoutingBridge.onNotificationSnoozed`
// while the session is active. Guests have no session graph and schedule nothing.
//
// Session end. `quiesce()` unregisters this device's APNs row
// (`APNSRegistrationManager.handleSignOut()`, which keeps a removal claim when the
// backend does not acknowledge). `invalidate()` sends nothing: it retains that claim
// (`retainRemovalClaimForTeardown()`), zeroes the icon badge
// (`NotificationInboxModel.endSession()`) and removes every pending and delivered
// local request the account created (`LocalNotificationScheduler.removeAllForSessionEnd()`).
//
// Server pushes. `PushCategoryRegistrar` registers `PushCategoryTable`'s categories,
// whose identifiers are the server's `aps.category` strings. `AppDelegate` passes each
// response to `PushRoutingBridge.respond(to:)` and calls its completion handler when
// that returns: a tap is routed through `AppModel.wirePushRouting()`'s handler at once;
// Snooze returns once the owner's add settles, bounded (`PushResponseDispatch`).
public enum NotificationsFeature {
    public static let moduleName = "NotificationsFeature"
}
