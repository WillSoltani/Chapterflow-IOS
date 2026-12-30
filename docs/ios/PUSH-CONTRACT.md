# Push and local notification contract

What the iOS app executes for notifications, as of W5-NOTIFY-PUSH. Every type named
here is constructed or called by production code; `NotificationsFeatureReachabilityTests`
fails if this document names a ChapterFlow type that production does not declare, or a
NotificationsFeature screen or coordinator that production never constructs.

---

## Permission

- Onboarding's notifications step asks first:
  `NotificationPromptCoordinator` (OnboardingFeature) asks
  `UNUserNotificationCenter.requestAuthorization` at most once, from the step the
  reader reached.
- A reader iOS was never asked for (they chose Not Now, skipped setup, or finished
  onboarding on the web) gets one Turn On Notifications button in Settings and in
  Notification Settings, only while iOS reports the permission as not determined. Both
  buttons call `APNSRegistrationManager.requestPermission()`, which asks iOS once, then
  re-reads the status and runs the normal registration. Nothing asks without a tap.
- The server pushes only while the account's `settings.notifications.channels.push` is
  `true`. When iOS allows notifications after either action (the onboarding step or a
  Turn On Notifications tap, also when iOS had allowed them already), the app turns that
  switch on as an ordinary preference change: retained in the account's own store, sent
  once the server's values have loaded, re-sent after a failure or a relaunch. A refusal
  changes nothing. No launch, refresh or foreground turns the switch on, so a reader who
  turned Push Notifications off stays off until they act again.
- iOS can allow notifications without either action: in iOS Settings, or in an app
  version older than this rule. The switch then stays off, so Settings shows
  "Reminders only" instead of "On", says that other push notifications are off for the
  account, and offers the same Turn On Notifications button. That tap turns the switch
  on; iOS is not asked again. Settings says "Turning on" while that change is on its way
  and "On" after the server has confirmed it. If the server refuses the change, Settings
  goes back to "Reminders only", and another tap sends it again. While the account's
  settings cannot be loaded and no change is waiting, the row shows only what this device
  knows: "On" for a registered device.
- Everything else only reads permission. `NotificationAuthorizer.currentStatus()`
  feeds `APNSRegistrationManager` (it registers a device token only while permission
  is authorized or provisional) and `NotificationSettingsModel` (Notification Settings
  shows the status and, when it is denied, a link to iOS Settings).
- Without permission the local scheduler adds nothing, and the Reminders section of
  Notification Settings says reminders need permission.

## One owner per signed-in account

`SessionPrivateGraph` builds one `SessionNotifications` per account session. It holds
that account's `APNSRegistrationManager`, `NotificationSettingsModel` and
`NotificationInboxModel`, and it is the only code that schedules a local notification.
Guests have no session graph, so they schedule nothing.

### Local reminders

- Kinds: the daily reading reminder, streak at risk, commitment follow-up and review
  due (`LocalReminderKinds.locallyScheduledTypes`). The first three are the backend's
  `IOS_LOCALLY_SCHEDULED_NOTIFICATION_TYPES` (`infra/lambda/lib/cron-push.ts:66-70`),
  which the cron never pushes to an iOS device; no server path sends `review_due`.
  So no nudge arrives twice.
- Triggers: session activation and resume; every foreground and every move to the
  background (`UIApplication.willEnterForegroundNotification` and
  `didEnterBackgroundNotification`, observed by the owner itself; the background pass
  re-reads the streak and the due-review total, so a reading or review done in this visit reaches
  the reminders before the app is suspended. It runs in the seconds iOS grants after
  the move and requests no extra background time: if it is suspended first, it
  finishes on the next resume);
  every change of the settings model's preferences, including the onboarding reminder
  answer `OnboardingReminderBridge` writes into that model; and every commitment change
  `CommitmentRepository` announces after the server confirmed it.
- Inputs: the preferences the settings screen shows (server values with this device's
  unsynced change laid over them; nothing is touched while they are unknown); the
  streak from the account's engagement repository, re-read from the server on every
  pass and accepted only when the server answered it today, never from a cached copy
  (`readToday`, `confirmedStreak`; `readToday` is the server's last active day being
  today, which a passed chapter quiz moves and reading alone does not, so reading alone
  never cancels the streak warning); the server's total of cards due now from
  `GET /book/me/reviews?mode=stats` through the same repository, also re-read on every
  pass (the review-due reminder fires two hours after a pass that found cards due, and a
  pass that finds none withdraws it; no deployed producer this app calls names a card's
  future due date); the list from `GET /book/me/commitments`. A source that
  failed leaves its kind's pending request as it was.
- While the app stays in the foreground, a local request that fires reaches
  `AppDelegate`'s `willPresent`, which asks `NotificationPresentationGate.shared` first.
  The active session's owner re-reads the streak for the streak warning (and its snoozed
  copy): when the server confirms a reading today the warning is not shown and a pass
  withdraws it. An unknown streak, any other notification, or no session (or no answer
  within three seconds) shows it.
- Each pass derives every kind it may touch from scratch through
  `LocalNotificationScheduler`, under stable `cf.local.*` identifiers, with the
  category and `type`/`route` of the matching server push. Quiet hours move a request
  only while `quietHoursEnabled` is true and both times are well formed.
- The scheduler runs without the `NotificationCoordinator` gate, so no process-wide
  ledger or daily cap is consulted, and one account's history cannot suppress another
  account's reminders.
- `CommitmentRepository` and `ReviewNotificationScheduler` schedule nothing.

### Snooze

`PushRoutingBridge` hands every Snooze tap to `NotificationSnoozeResponder.shared`. While
an account's session is active its owner has installed a handler there, so the account's
current quiet hours apply. When the tap launches the app in the background (it was not
running, so no session has started), the responder adds the copy itself, with the quiet
hours that account's owner last recorded on this device (unknown preferences move
nothing). Either way a tap adds exactly one `cf.local.snooze.*` copy of the notification at
`NotificationCoordinator.snoozeFireDate(from:cal:)`, moved out of quiet hours
(`NotificationSnoozePolicy`), and opens nothing. Session end removes the handler and the
record, so with no account session live on this device (signed out, a guest) Snooze
schedules nothing. `AppDelegate` awaits `PushRoutingBridge.respond(to:)` and only then
calls its completion handler, so the handler runs after the add settles, bounded by
`PushResponseDispatch.snoozeBound`.

### Session end

- `quiesce()` (explicit sign-out, before it is confirmed) is the only step that sends
  `POST /book/me/devices/unregister` (`APNSRegistrationManager.handleSignOut()`). A
  removal the backend does not acknowledge stays as a removal claim in the account's
  own namespace. It also clears the settings and inbox state and sets the icon badge
  to 0.
- `invalidate()` (every session end: sign-out, session expiry, Reauth "Sign In Again",
  account switch, account deletion) sends no request. It retains a removal claim for a
  device token the backend has not acknowledged removing, sets the icon badge to 0, and
  removes every pending and delivered request the account created: `cf.local.*`
  (snoozed copies included) and the retired `commitment_followup_<id>` and
  `review-due-<epoch>` identifiers.
- A retained removal claim is drained by the same account's next session start, before
  any registration, and cleared only when the backend acknowledges. Another account's
  session never reads, drains or clears it. Until the first account signs in again, its
  device row may still deliver its pushes to this device (owner question 2 of the
  W5-NOTIFY-PUSH report).

## Icon badge

`NotificationInboxModel` writes the badge through `AppIconBadge.system`
(`SystemBadgeSink`, which writes nothing without badge permission): the server's
`unreadCount` after an inbox answer from this attempt, 0 after an acknowledged
mark-all-read, and 0 at every session end. A cached page, a failed fetch and an
unacknowledged mark-all-read leave it unchanged.

## Server pushes

- `PushCategoryRegistrar` registers `PushCategoryTable`'s categories at launch; their
  identifiers are the server's `aps.category` strings (`push-payload-core.ts:95-257`),
  plus the local-only review-due category.
- `AppModel.wirePushRouting()` installs the tap handler. Every registered action either
  opens the notification's route or snoozes (`PushResponseDispatch`).
- `PushRoutingBridge.notificationCoordinator` is not set by production code, so no
  notification open or receipt is reported to analytics.
