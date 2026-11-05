import CoreKit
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
///   ``LocalNotificationScheduler/removeAllForSessionEnd()`` clears. The id is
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

// MARK: - NotificationSnoozeResponder

/// Who answers a Snooze tap (invariant 19). Platform-neutral, so every branch
/// runs under host tests; `PushRoutingBridge` only hands it the response's
/// content and request identifier (``PushResponseDispatch/respond(actionIdentifier:content:requestIdentifier:route:responder:bound:)``).
///
/// - **An account session is active.** Its local-reminder owner installed a
///   handler (``install(owner:_:)``), and the tap goes to it, so the account's
///   current quiet hours apply.
/// - **The tap launched the app in the background** (it was not running, so no
///   session has started and no handler is installed). The snoozed copy is added
///   here, directly, through ``NotificationSnoozePolicy`` with the quiet hours the
///   account's owner last recorded (``record(account:preferences:)``; unknown
///   quiet hours move nothing, as for the owner), under the same
///   `cf.local.snooze.` id that session end removes.
/// - **No account session is live on this device** (no record: signed out, a
///   guest, or every session ended). Nothing is scheduled: there is no account
///   to schedule under, and a copy would outlive the session that could remove
///   it. ``canRespond`` is then `false` and the dispatch reports
///   ``PushResponseDispatchOutcome/snoozeUnhandled``.
@MainActor
public final class NotificationSnoozeResponder {

    public typealias Handler = @MainActor @Sendable (UNNotificationContent, String) async -> Void

    /// What one Snooze tap did.
    public enum Outcome: Sendable, Equatable {
        /// The active session's owner handled it.
        case handledBySession
        /// No session was running; the copy was added here.
        case scheduledWithoutSession
        /// No session was running and the center refused the add.
        case notScheduled
        /// No account session is live on this device: nothing to schedule under.
        case noAccountSession
    }

    /// The device's responder: the system notification center and the app's
    /// standard defaults (the record holds quiet-hours times, nothing private).
    public static let shared = NotificationSnoozeResponder(
        center: SystemNotificationSchedulingCenter(), clock: SystemNotificationClock(), defaults: .standard
    )

    static let recordKey = "com.chapterflow.notifications.snooze-session.v1"

    private let center: any NotificationSchedulingCenter
    private let clock: any NotificationClock
    private let defaults: UserDefaults
    /// Snooze's log, emitted from `NotificationCoordinator.swift` (a site the
    /// diagnostic emission census lists).
    private var log: AppLog { NotificationCoordinator.snoozeLog }
    private var owner: UUID?
    private var handler: Handler?

    public init(center: any NotificationSchedulingCenter, clock: any NotificationClock, defaults: UserDefaults) {
        self.center = center
        self.clock = clock
        self.defaults = defaults
    }

    /// Whether an active session's handler is installed.
    public var hasSessionHandler: Bool { handler != nil }

    /// Whether a tap would schedule anything: a session handler, or a live
    /// account session recorded on this device.
    public var canRespond: Bool { handler != nil || storedRecord() != nil }

    // MARK: - The active session's handler

    public func install(owner: UUID, _ handler: @escaping Handler) {
        self.owner = owner
        self.handler = handler
    }

    /// Removes the handler only if `owner` installed the current one, so a scope
    /// ending after the next one activated removes nothing.
    public func remove(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        handler = nil
    }

    // MARK: - The live account session's record

    /// Records that `account`'s session is live on this device, with the quiet
    /// hours its preferences put in force (`nil` preferences: unknown).
    public func record(account: String, preferences: NotificationPreferences?) {
        let record = Record(
            account: account,
            quietHoursKnown: preferences != nil,
            quietHoursEnabled: preferences?.quietHoursEnabled ?? false,
            quietHoursStart: preferences?.quietHoursStart,
            quietHoursEnd: preferences?.quietHoursEnd
        )
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: Self.recordKey)
    }

    /// Clears the record at `account`'s session end. A record another account
    /// wrote since is left alone.
    public func forget(account: String) {
        guard storedRecord()?.account == account else { return }
        defaults.removeObject(forKey: Self.recordKey)
    }

    // MARK: - A tap

    /// Answers one Snooze tap; returns once its add has settled.
    @discardableResult
    public func respond(to content: UNNotificationContent, identifier: String) async -> Outcome {
        if let handler {
            await handler(content, identifier)
            return .handledBySession
        }
        guard let record = storedRecord() else {
            log.info("Snooze with no account session on this device: nothing scheduled")
            return .noAccountSession
        }
        let request = NotificationSnoozePolicy.request(
            snoozing: content, originalIdentifier: identifier, now: clock.now,
            prefs: record.preferences, calendar: .current
        )
        do {
            try await center.addRequest(request)
            return .scheduledWithoutSession
        } catch {
            log.warning("Snooze without a session failed: \(error)")
            return .notScheduled
        }
    }

    private func storedRecord() -> Record? {
        defaults.data(forKey: Self.recordKey).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    private struct Record: Codable {
        let account: String
        let quietHoursKnown: Bool
        let quietHoursEnabled: Bool
        let quietHoursStart: String?
        let quietHoursEnd: String?

        var preferences: NotificationPreferences? {
            guard quietHoursKnown else { return nil }
            return NotificationPreferences(
                quietHoursEnabled: quietHoursEnabled, quietHoursStart: quietHoursStart, quietHoursEnd: quietHoursEnd
            )
        }
    }
}

// MARK: - NotificationPresentationGate

/// Whether a notification arriving while the app is in the foreground is shown
/// (`AppDelegate.userNotificationCenter(_:willPresent:)`). The active session's
/// owner installs its check here (AppFeature's `SessionNotifications.shouldPresent(_:)`);
/// without one, or when the check does not answer within ``bound``, the
/// notification is shown as before.
@MainActor
public final class NotificationPresentationGate {
    public typealias Check = @MainActor @Sendable (String) async -> Bool

    public static let shared = NotificationPresentationGate()
    /// How long `willPresent` waits for the session's check (a server read).
    public static let bound: Duration = .seconds(3)

    private var owner: UUID?
    private var check: Check?

    public init() {}

    public var hasSessionCheck: Bool { check != nil }

    public func install(owner: UUID, _ check: @escaping Check) {
        self.owner = owner
        self.check = check
    }

    /// Removes the check only if `owner` installed the current one.
    public func remove(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        check = nil
    }

    /// Answers within `bound` even when the check ignores cancellation: a check
    /// still running at the bound is cancelled and not waited for, and the
    /// notification is shown.
    public func shouldPresent(_ identifier: String, bound: Duration = NotificationPresentationGate.bound) async -> Bool {
        guard let check else { return true }
        let checking = Task { await check(identifier) }
        switch await BoundedSettlement.run(within: bound, { _ = await checking.value }) {
        case .settled:
            return await checking.value
        case .timedOut:
            checking.cancel()
            return true
        }
    }
}
