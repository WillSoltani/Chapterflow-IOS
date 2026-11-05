import Foundation
@preconcurrency import UserNotifications

// MARK: - NotificationQuietHours

/// The quiet-hours window this device honours, or no window at all.
///
/// One rule, shared by every local request (reminders and snoozed copies) and
/// matching the server's push gate (W1-BE-INFRA-IAP invariant 7,
/// `push-fanout-core.ts:102-112`): quiet hours are in force only while
/// `quietHoursEnabled` is `true` **and** both `quietHoursStart` and
/// `quietHoursEnd` are well-formed `HH:MM`
/// (``NotificationPreferences/quietHoursInForce``). An absent or `false` flag
/// moves nothing, even when both times are stored — the web saves default times
/// the user never chose.
///
/// The window is `[start, end)`; `start > end` spans midnight (22:00 → 08:00);
/// `start == end` is empty. Times are read in the device's calendar, the zone
/// the settings screen sends as `reminderTimezone` whenever a time changes.
public struct NotificationQuietHours: Sendable, Equatable {

    /// Minute of the day (0-1439) the window opens, inclusive.
    public let startMinute: Int
    /// Minute of the day (0-1439) the window closes, exclusive.
    public let endMinute: Int

    /// The window `prefs` puts in force, or `nil` when quiet hours are off.
    public init?(_ prefs: NotificationPreferences) {
        guard prefs.quietHoursInForce,
              let start = prefs.quietHoursStart.flatMap(Self.minuteOfDay),
              let end = prefs.quietHoursEnd.flatMap(Self.minuteOfDay) else { return nil }
        self.init(startMinute: start, endMinute: end)
    }

    public init(startMinute: Int, endMinute: Int) {
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    /// Whether `minuteOfDay` (0-1439) falls inside `[start, end)`.
    public func contains(minuteOfDay: Int) -> Bool {
        Self.window(contains: minuteOfDay, startMinute: startMinute, endMinute: endMinute)
    }

    /// A one-shot request inside the window moves to the end of the window: the
    /// same day's `end` when that is still ahead of `date`, otherwise the next
    /// day's (a midnight-spanning window entered before midnight). A date
    /// outside the window is returned unchanged.
    public func movingOneShot(_ date: Date, calendar: Calendar) -> Date {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        guard contains(minuteOfDay: minute) else { return date }

        var endComps = calendar.dateComponents([.year, .month, .day], from: date)
        endComps.hour = endMinute / 60
        endComps.minute = endMinute % 60
        endComps.second = 0
        guard var moved = calendar.date(from: endComps) else { return date }
        if moved <= date {
            moved = calendar.date(byAdding: .day, value: 1, to: moved) ?? moved
        }
        return moved
    }

    /// The daily reminder's time of day: unchanged outside the window, else the
    /// first minute outside it (the window's exclusive `end`).
    public func movingDailyTime(hour: Int, minute: Int) -> (hour: Int, minute: Int) {
        guard contains(minuteOfDay: hour * 60 + minute) else { return (hour, minute) }
        return (endMinute / 60, endMinute % 60)
    }

    // MARK: - Shared arithmetic

    /// `[start, end)` membership, midnight-spanning when `start > end`, empty
    /// when `start == end`.
    static func window(contains minuteOfDay: Int, startMinute: Int, endMinute: Int) -> Bool {
        if startMinute == endMinute { return false }
        if startMinute < endMinute {
            return minuteOfDay >= startMinute && minuteOfDay < endMinute
        }
        return minuteOfDay >= startMinute || minuteOfDay < endMinute
    }

    /// Minute of the day for a well-formed `HH:MM`
    /// (``NotificationPreferences/isWellFormedTime(_:)``), else `nil`.
    static func minuteOfDay(_ value: String) -> Int? {
        guard NotificationPreferences.isWellFormedTime(value) else { return nil }
        let parts = value.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]) else { return nil }
        return hour * 60 + minute
    }
}

// MARK: - NotificationSnoozePolicy

/// What a Snooze tap produces (OD-14, invariant 19): exactly one local request
/// that re-delivers the notification's own content once, later.
///
/// - **When:** ``NotificationCoordinator/snoozeFireDate(from:cal:)`` (20:00 the
///   same evening before 18:00, otherwise two hours on), moved to the end of the
///   quiet-hours window when it lands inside one (``NotificationQuietHours``).
///   When the account's preferences are unknown the quiet hours are unknown too,
///   and the proposed time stands: the user asked for the re-delivery.
/// - **Under:** `cf.local.snooze.<original>`, inside the `cf.local.` namespace
///   ``LocalNotificationScheduler/cancelAll()`` clears at session end. The id is
///   stable per original notification, so snoozing it again replaces the
///   pending copy instead of stacking a second one.
/// - **What:** a copy of the notification's content (title, subtitle, body,
///   category, thread, sound, `userInfo` — so a tap on the copy routes exactly as
///   the original did), minus the app-icon badge number (a server push's
///   `aps.badge` is the unread count at send time; re-applying it later would
///   show a count nobody confirmed) and minus attachments (a delivered
///   notification's attachment files belong to the system's store).
/// - **Where to:** nowhere. Snooze is a background action; it opens no screen
///   (``PushResponseRouting``).
public enum NotificationSnoozePolicy {

    /// Identifier namespace of every snoozed copy.
    public static let identifierPrefix = "cf.local.snooze."

    /// The snoozed copy's identifier for a notification whose request
    /// identifier is `originalIdentifier` (a server push's APNs id, or a
    /// `cf.local.*` reminder id). Idempotent: a snoozed copy keeps its id.
    public static func identifier(snoozing originalIdentifier: String) -> String {
        if originalIdentifier.hasPrefix(identifierPrefix) { return originalIdentifier }
        let localPrefix = "cf.local."
        let base = originalIdentifier.hasPrefix(localPrefix)
            ? String(originalIdentifier.dropFirst(localPrefix.count))
            : originalIdentifier
        return identifierPrefix + base
    }

    /// When the snoozed copy fires.
    public static func fireDate(
        now: Date,
        prefs: NotificationPreferences?,
        calendar: Calendar
    ) -> Date {
        let proposed = NotificationCoordinator.snoozeFireDate(from: now, cal: calendar)
        guard let prefs, let quietHours = NotificationQuietHours(prefs) else { return proposed }
        return quietHours.movingOneShot(proposed, calendar: calendar)
    }

    /// The one request a Snooze tap adds.
    public static func request(
        snoozing content: UNNotificationContent,
        originalIdentifier: String,
        now: Date,
        prefs: NotificationPreferences?,
        calendar: Calendar
    ) -> UNNotificationRequest {
        let copy = (content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        copy.badge = nil
        copy.attachments = []
        let fireDate = fireDate(now: now, prefs: prefs, calendar: calendar)
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireDate)
        return UNNotificationRequest(
            identifier: identifier(snoozing: originalIdentifier),
            content: copy,
            trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        )
    }
}
