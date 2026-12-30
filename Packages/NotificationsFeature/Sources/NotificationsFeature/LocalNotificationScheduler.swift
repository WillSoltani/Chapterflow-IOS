import Foundation
@preconcurrency import UserNotifications
import Models
import CoreKit

// MARK: - Clock abstraction

/// Injectable clock so tests can assert on scheduling without touching wall time.
public protocol NotificationClock: Sendable {
    var now: Date { get }
}

public struct SystemNotificationClock: NotificationClock, Sendable {
    public init() {}
    public var now: Date { Date() }
}

/// A clock that returns a fixed, mutable date. `@unchecked Sendable` — mutate
/// only from the `@MainActor` test context.
public final class FixedNotificationClock: NotificationClock, @unchecked Sendable {
    public var now: Date
    public init(now: Date) { self.now = now }
}

// MARK: - Stable notification identifiers

/// Stable `UNNotificationRequest` identifiers used by `LocalNotificationScheduler`.
///
/// Using one identifier per kind means rescheduling replaces the prior request
/// instead of accumulating duplicates.
public enum LocalNotificationID {
    /// Daily reading reminder (repeating).
    public static let dailyReading   = "cf.local.daily-reading"
    /// Evening streak-at-risk reminder (one-shot, cancelled on reading).
    public static let streakAtRisk   = "cf.local.streak-at-risk"
    /// Next FSRS review batch due (one-shot, cancelled on session complete).
    public static let reviewDue      = "cf.local.review-due"
    /// Per-commitment follow-up. Stable across reschedules because it embeds the server ID.
    public static func commitment(_ id: String) -> String { "cf.local.commitment.\(id)" }
    /// Set of all non-commitment identifiers for bulk operations.
    public static let fixed: Set<String> = [dailyReading, streakAtRisk, reviewDue]
    /// Every identifier prefix a session's local requests have used: this
    /// scheduler's (snoozed copies included), and the two retired direct paths
    /// (`CommitmentRepository`'s `commitment_followup_<id>`,
    /// `ReviewNotificationScheduler`'s `review-due-<epoch>`). Session end removes
    /// pending and delivered requests under all of them (invariant 17).
    public static let sessionPrefixes = ["cf.local.", "commitment_followup_", "review-due-"]
}

// MARK: - Local kinds

/// The kinds a reschedule may touch. A kind left out keeps whatever request it
/// has: its input could not be loaded, so it is neither cancelled nor
/// scheduled from a guess (invariant 15).
public struct LocalReminderKinds: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let readingReminder = LocalReminderKinds(rawValue: 1 << 0)
    public static let streakAtRisk = LocalReminderKinds(rawValue: 1 << 1)
    public static let reviewDue = LocalReminderKinds(rawValue: 1 << 2)
    public static let commitmentFollowup = LocalReminderKinds(rawValue: 1 << 3)
    public static let all: LocalReminderKinds = [.readingReminder, .streakAtRisk, .reviewDue, .commitmentFollowup]

    /// The push types this device schedules locally. Mirrors the backend's
    /// `IOS_LOCALLY_SCHEDULED_NOTIFICATION_TYPES` (`infra/lambda/lib/cron-push.ts:66-70`
    /// @ f6c776d: `reading_reminder`, `streak_at_risk`, `commitment_followup`),
    /// which the cron never sends to an iOS device, plus `review_due`, which no
    /// server path sends (`push-payload-core.ts` has no `review_due` case). So no
    /// nudge reaches an iOS device twice (invariant 16).
    public static let locallyScheduledTypes: [PushNotificationType] = [
        .readingReminder, .streakAtRisk, .commitmentFollowup, .reviewDue,
    ]
}

// MARK: - Scheduling input

/// All inputs the scheduler needs to decide what to schedule.
///
/// Pass fresh values on every reschedule call; the scheduler derives the full
/// pending set from scratch and replaces whatever was there before.
public struct LocalSchedulerInput: Sendable {
    /// Current notification preferences (from P9.2 settings).
    public let prefs: NotificationPreferences
    /// Locally cached FSRS cards with their due dates.
    public let cards: [FsrsCard]
    /// The user's active commitments.
    public let commitments: [Commitment]
    /// `true` when the server's last active day is today: a passed chapter quiz moves it, reading alone never does.
    public let readToday: Bool
    /// The streak the SERVER confirmed (`GET /book/me/streak` `currentStreak`),
    /// or `nil` when this caller has no confirmed streak to state. A
    /// streak-at-risk reminder is a claim that there is a streak to lose, so it
    /// is scheduled only for a confirmed streak above zero (CL-096, OD-14).
    public let confirmedStreak: Int?
    /// The server's due-now total (`?mode=stats` `dueCards`); `nil`: not read.
    public let reviewsDueNow: Int?

    public init(
        prefs: NotificationPreferences,
        cards: [FsrsCard],
        commitments: [Commitment],
        readToday: Bool,
        confirmedStreak: Int? = nil,
        reviewsDueNow: Int? = nil
    ) {
        self.prefs       = prefs
        self.cards       = cards
        self.commitments = commitments
        self.readToday   = readToday
        self.confirmedStreak = confirmedStreak
        self.reviewsDueNow = reviewsDueNow
    }
}

// MARK: - LocalNotificationScheduler

/// Central scheduler for all ChapterFlow local notifications.
///
/// Call `reschedule(input:)` whenever the user's state changes (prefs update,
/// reading session ends, reviews complete, new commitment created). Uses stable
/// per-kind identifiers so every reschedule is idempotent — no duplicates.
///
/// Quiet hours (``NotificationQuietHours``): only while
/// ``NotificationPreferences/quietHoursInForce`` (the flag is `true` and both
/// times are well-formed `HH:MM`), a one-shot request whose trigger falls inside
/// `[quietHoursStart, quietHoursEnd)` moves to the end of the window, and the
/// repeating daily reading reminder moves to the first minute outside it.
///
/// Every request uses the category of the matching server push type
/// (``PushNotificationType/categoryIdentifier``) and carries the same `type` and,
/// where the server has one, the same `route` a server push of that type does
/// (`push-payload-core.ts:167-215`), so a tap and the category's actions behave
/// the same whichever side delivered it. Copy is localized (`String(localized:)`).
@Observable
@MainActor
public final class LocalNotificationScheduler {

    // MARK: - Dependencies

    private let center: any NotificationSchedulingCenter
    private let clock: any NotificationClock
    private let coordinator: (any CoordinatorGate)?
    private let log = AppLog(category: .notifications)

    // MARK: - Init

    public init(
        center: any NotificationSchedulingCenter = SystemNotificationSchedulingCenter(),
        clock: any NotificationClock = SystemNotificationClock(),
        coordinator: (any CoordinatorGate)? = nil
    ) {
        self.center      = center
        self.clock       = clock
        self.coordinator = coordinator
    }

    // MARK: - Full reschedule

    /// Derives the complete set of local notifications from `input` and replaces
    /// any previously scheduled local notifications of the same kinds.
    ///
    /// Safe to call after every significant state change — it is idempotent.
    public func reschedule(input: LocalSchedulerInput) async {
        await reschedule(input: input, kinds: .all)
    }

    /// Derives only `kinds` from `input`; every other kind's request is left
    /// exactly as it is. Without notification permission nothing is added.
    public func reschedule(input: LocalSchedulerInput, kinds: LocalReminderKinds) async {
        guard await center.isAuthorized() else {
            log.info("LocalNotificationScheduler: skipping — not authorized")
            return
        }

        let cal = Calendar.current
        let now = clock.now

        if kinds.contains(.readingReminder) {
            await scheduleReadingReminder(prefs: input.prefs, cal: cal)
        }
        if kinds.contains(.streakAtRisk) {
            await scheduleStreakAtRisk(
                prefs: input.prefs, readToday: input.readToday, confirmedStreak: input.confirmedStreak, cal: cal, now: now
            )
        }
        if kinds.contains(.reviewDue) {
            await scheduleReviewDue(prefs: input.prefs, cards: input.cards, dueNow: input.reviewsDueNow, cal: cal, now: now)
        }
        if kinds.contains(.commitmentFollowup) {
            await scheduleCommitments(prefs: input.prefs, commitments: input.commitments, cal: cal, now: now)
        }
    }

    // MARK: - Targeted cancellations

    /// Cancel the streak-at-risk reminder (call when the server counts today for the streak).
    public func cancelAtRiskReminder() async {
        removeKind(LocalNotificationID.streakAtRisk)
        log.info("Cancelled streak-at-risk reminder")
    }

    /// Cancel the review-due reminder (call when the user completes their review session).
    public func cancelReviewReminder() async {
        removeKind(LocalNotificationID.reviewDue)
        log.info("Cancelled review-due reminder")
    }

    /// Cancel the follow-up reminder for a specific commitment (call on reflection submit).
    public func cancelCommitmentReminder(id: String) async {
        removeKind(LocalNotificationID.commitment(id))
        log.info("Cancelled commitment reminder: \(id)")
    }

    /// Removes a kind's pending request together with its snoozed copy: a
    /// reminder whose claim stopped being true (the streak is kept for today, no card is
    /// due, the kind was switched off) must not come back through Snooze.
    private func removeKind(_ identifier: String) {
        center.removeRequests(withIdentifiers: [
            identifier, NotificationSnoozePolicy.identifier(snoozing: identifier),
        ])
    }

    /// Cancel all local notifications scheduled by this scheduler.
    public func cancelAll() async {
        let pending = await center.pendingRequests()
        let ours = pending
            .map(\.identifier)
            .filter { $0.hasPrefix("cf.local.") }
        center.removeRequests(withIdentifiers: ours)
        log.info("Cancelled all local notifications (\(ours.count))")
    }

    /// Removes every pending and delivered request a session created, under
    /// every prefix in ``LocalNotificationID/sessionPrefixes`` (snoozed copies
    /// and the retired direct paths' ids included). Touches nothing else.
    public func removeAllForSessionEnd() async {
        func ours(_ identifier: String) -> Bool {
            LocalNotificationID.sessionPrefixes.contains { identifier.hasPrefix($0) }
        }
        let pending = await center.pendingRequests().map(\.identifier).filter(ours)
        center.removeRequests(withIdentifiers: pending)
        let delivered = await center.deliveredIdentifiers().filter(ours)
        center.removeDeliveredRequests(withIdentifiers: delivered)
        log.info("Session end removed \(pending.count) pending and \(delivered.count) delivered local notifications")
    }

    // MARK: - Snooze

    /// Adds the one request a Snooze tap produces (``NotificationSnoozePolicy``):
    /// the notification's content again at
    /// ``NotificationCoordinator/snoozeFireDate(from:cal:)``, moved out of quiet
    /// hours, under a `cf.local.snooze.` identifier that session end clears.
    /// `prefs` are the account's current preferences, or `nil` when unknown
    /// (then nothing is moved). Bypasses the coordinator gate — Snooze is a
    /// direct user action. Returns once the add has settled: `true` when the
    /// center accepted it.
    @discardableResult
    public func snooze(
        _ content: UNNotificationContent,
        originalIdentifier: String,
        prefs: NotificationPreferences?
    ) async -> Bool {
        let request = NotificationSnoozePolicy.request(
            snoozing: content,
            originalIdentifier: originalIdentifier,
            now: clock.now,
            prefs: prefs,
            calendar: .current
        )
        do {
            try await center.addRequest(request)
            log.info("Snoozed \(originalIdentifier) as \(request.identifier)")
            return true
        } catch {
            log.warning("Snooze failed for \(originalIdentifier): \(error)")
            return false
        }
    }

    /// Reschedule a pending notification with the same identifier at a new fire date.
    ///
    /// Bypasses the coordinator gate — snooze is a direct user action.
    public func snoozeRequest(
        identifier: String,
        content: UNNotificationContent,
        until fireDate: Date
    ) async {
        center.removeRequests(withIdentifiers: [identifier])
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await center.addRequest(request)
            log.info("Snoozed \(identifier) until \(fireDate.formatted())")
        } catch {
            log.warning("Snooze failed for \(identifier): \(error)")
        }
    }

    // MARK: - Coordinator-gated add helper

    /// Asks the coordinator whether to schedule, adds the request if permitted,
    /// then notifies the coordinator on success.
    private func gatedAdd(
        _ request: UNNotificationRequest,
        type: PushNotificationType,
        targetId: String?,
        prefs: NotificationPreferences
    ) async {
        let priority = type.coordinatorPriority
        if let gate = coordinator {
            let ok = await gate.shouldSchedule(
                type: type,
                targetId: targetId,
                prefs: prefs,
                priority: priority
            )
            guard ok else { return }
        }
        do {
            try await center.addRequest(request)
            await coordinator?.didSchedule(type: type, targetId: targetId)
        } catch {
            log.warning("Failed to schedule \(type.rawValue): \(error)")
        }
    }

    // MARK: - Reading reminder

    private func scheduleReadingReminder(
        prefs: NotificationPreferences,
        cal: Calendar
    ) async {
        guard prefs.readingReminderEnabled else {
            removeKind(LocalNotificationID.dailyReading)
            return
        }

        guard let (hour, minute) = parseHHMM(prefs.reminderTimeLocal) else {
            log.warning("Invalid reminderTimeLocal format: \(prefs.reminderTimeLocal)")
            return
        }

        // The first minute outside quiet hours, when they are in force.
        var (adjHour, adjMinute) = (hour, minute)
        if let quietHours = NotificationQuietHours(prefs) {
            (adjHour, adjMinute) = quietHours.movingDailyTime(hour: hour, minute: minute)
        }

        var comps = DateComponents()
        comps.hour   = adjHour
        comps.minute = adjMinute
        comps.second = 0

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Time to read")
        content.body  = String(localized: "Open ChapterFlow and read a chapter.")
        content.sound = .default
        content.categoryIdentifier = PushNotificationType.readingReminder.categoryIdentifier
        content.threadIdentifier   = "cf.reading"
        content.interruptionLevel  = .passive
        // push-payload-core.ts:167-178
        content.userInfo           = [
            "type": PushNotificationType.readingReminder.rawValue,
            "route": "chapterflow://home",
        ]

        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
        let request = UNNotificationRequest(
            identifier: LocalNotificationID.dailyReading,
            content: content,
            trigger: trigger
        )

        await gatedAdd(request, type: .readingReminder, targetId: nil, prefs: prefs)
        log.info("Scheduled daily reading reminder at \(adjHour):\(String(format: "%02d", adjMinute))")
    }

    // MARK: - Streak-at-risk reminder

    private func scheduleStreakAtRisk(
        prefs: NotificationPreferences,
        readToday: Bool,
        confirmedStreak: Int?,
        cal: Calendar,
        now: Date
    ) async {
        guard prefs.streakReminderEnabled else {
            removeKind(LocalNotificationID.streakAtRisk)
            return
        }

        // "Your streak is at risk" claims there is a streak. Unknown or zero is
        // no streak to lose, so any pending warning goes (CL-096).
        guard let confirmedStreak, confirmedStreak > 0 else {
            removeKind(LocalNotificationID.streakAtRisk)
            return
        }

        if readToday {
            removeKind(LocalNotificationID.streakAtRisk)
            return
        }

        // Fire at 20:00 local time today if that is still in the future; otherwise skip.
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        comps.hour   = 20
        comps.minute = 0
        comps.second = 0

        guard var fireDate = cal.date(from: comps), fireDate > now else { return }

        fireDate = adjustForQuietHours(fireDate, prefs: prefs, cal: cal)

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Your streak is at risk")
        content.body  = String(localized: "Pass a chapter quiz today to keep your streak alive.")
        content.sound = .default
        content.categoryIdentifier = PushNotificationType.streakAtRisk.categoryIdentifier
        content.threadIdentifier   = "cf.streak"
        content.interruptionLevel  = .timeSensitive
        // push-payload-core.ts:180-190
        content.userInfo           = [
            "type": PushNotificationType.streakAtRisk.rawValue,
            "route": "chapterflow://progress/streak",
        ]

        let triggerComps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: triggerComps, repeats: false)
        let request = UNNotificationRequest(
            identifier: LocalNotificationID.streakAtRisk,
            content: content,
            trigger: trigger
        )

        await gatedAdd(request, type: .streakAtRisk, targetId: nil, prefs: prefs)
        log.info("Scheduled streak-at-risk reminder for \(fireDate.formatted())")
    }

    // MARK: - Review-due reminder

    /// How long after a pass the server says has cards due now their reminder
    /// fires. The owner re-derives it on each foreground and background, so it is
    /// that long after the reader last left the app with reviews still due.
    static let reviewsWaitingDelay: TimeInterval = 2 * 3600

    private func scheduleReviewDue(
        prefs: NotificationPreferences,
        cards: [FsrsCard],
        dueNow: Int?,
        cal: Calendar,
        now: Date
    ) async {
        guard prefs.reviewReminderEnabled else {
            removeKind(LocalNotificationID.reviewDue)
            return
        }

        // A deck of cards with `dueAt` reminds when its next card falls due (a
        // card already due is not reminded on its own, `fsrs.ts:236-238`). The
        // server's due-now total reminds ``reviewsWaitingDelay`` after this pass.
        let nextDue = cards.compactMap(\.dueDate).filter { $0 > now }.min()
        let waiting = nextDue == nil ? max(dueNow ?? 0, 0) : 0
        guard var fireDate = nextDue ?? (waiting > 0 ? now.addingTimeInterval(Self.reviewsWaitingDelay) : nil) else {
            removeKind(LocalNotificationID.reviewDue)   // nothing is due, and no card falls due later
            return
        }

        fireDate = adjustForQuietHours(fireDate, prefs: prefs, cal: cal)

        let dueCount = nextDue == nil ? waiting : cards.filter { card in
            guard let due = card.dueDate else { return card.state == .new }
            return due <= fireDate.addingTimeInterval(3600)   // cards due within 1hr of the reminder
        }.count

        let content = UNMutableNotificationContent()
        content.title = String(localized: "Reviews waiting")
        content.body  = Self.reviewDueBody(count: dueCount)
        content.sound = .default
        content.categoryIdentifier = PushNotificationType.reviewDue.categoryIdentifier
        content.threadIdentifier   = "cf.reviews"
        content.interruptionLevel  = .passive
        content.userInfo           = ["type": PushNotificationType.reviewDue.rawValue]

        let triggerComps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: triggerComps, repeats: false)
        let request = UNNotificationRequest(
            identifier: LocalNotificationID.reviewDue,
            content: content,
            trigger: trigger
        )

        await gatedAdd(request, type: .reviewDue, targetId: nil, prefs: prefs)
        log.info("Scheduled review-due reminder for \(fireDate.formatted()) (\(dueCount) cards)")
    }

    // MARK: - Commitment follow-up reminders

    private func scheduleCommitments(
        prefs: NotificationPreferences,
        commitments: [Commitment],
        cal: Calendar,
        now: Date
    ) async {
        // Cancel reminders for commitments that are no longer active.
        let activeIds = Set(commitments.filter { $0.status == .active }.map(\.id))
        let pending = await center.pendingRequests()
        let staleCommitmentIds = pending
            .map(\.identifier)
            .filter { $0.hasPrefix("cf.local.commitment.") }
            .filter { id in
                let cid = String(id.dropFirst("cf.local.commitment.".count))
                return !activeIds.contains(cid)
            }
        for staleId in staleCommitmentIds {
            removeKind(staleId)
        }

        // Schedule each active commitment whose follow-up is in the future.
        for commitment in commitments where commitment.status == .active {
            guard commitment.followUpDate > now else { continue }

            let fireDate = adjustForQuietHours(commitment.followUpDate, prefs: prefs, cal: cal)

            let content = UNMutableNotificationContent()
            content.title = String(localized: "Commitment check-in")
            content.body  = String(localized: "If \(commitment.ifStatement) — how did it go?")
            content.sound = .default
            content.categoryIdentifier = PushNotificationType.commitmentFollowup.categoryIdentifier
            content.threadIdentifier   = "cf.commitments"
            content.interruptionLevel  = .passive
            // push-payload-core.ts:201-215
            content.userInfo           = [
                "type": PushNotificationType.commitmentFollowup.rawValue,
                "route": "chapterflow://commitments/\(commitment.id)",
                "commitmentId": commitment.id,
            ]

            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let request = UNNotificationRequest(
                identifier: LocalNotificationID.commitment(commitment.id),
                content: content,
                trigger: trigger
            )

            await gatedAdd(
                request,
                type: .commitmentFollowup,
                targetId: commitment.id,
                prefs: prefs
            )
            log.info("Scheduled commitment reminder for \(commitment.id) at \(fireDate.formatted())")
        }
    }

    // MARK: - Quiet hours helpers

    /// Moves a one-shot `date` to the end of the quiet-hours window when it falls
    /// inside it (``NotificationQuietHours/movingOneShot(_:calendar:)``). Returns
    /// `date` unchanged when quiet hours are not in force or the date is clear.
    func adjustForQuietHours(_ date: Date, prefs: NotificationPreferences, cal: Calendar) -> Date {
        NotificationQuietHours(prefs)?.movingOneShot(date, calendar: cal) ?? date
    }

    // MARK: - Copy

    /// The review-due body: a real plural, inflected by Foundation for the
    /// rendering locale (`^[…](inflect: true)`), never an English `== 1` branch.
    static func reviewDueBody(count: Int) -> String {
        String(AttributedString(localized: "^[\(count) card](inflect: true) due for review.").characters)
    }

    // MARK: - Private parsing helpers

    /// Parses a "HH:MM" string into `(hour, minute)`. Returns `nil` on bad input.
    func parseHHMM(_ s: String) -> (Int, Int)? {
        let parts = s.split(separator: ":")
        guard parts.count == 2,
              let h = Int(parts[0]), h >= 0, h <= 23,
              let m = Int(parts[1]), m >= 0, m <= 59 else { return nil }
        return (h, m)
    }

    /// Returns `true` when `minuteOfDay` (0–1439) falls within `[start, end)`.
    /// Handles midnight-spanning ranges (e.g. 22:00 → 08:00).
    func isMinuteInQuietHours(
        _ minuteOfDay: Int,
        start: (Int, Int),
        end: (Int, Int)
    ) -> Bool {
        NotificationQuietHours.window(
            contains: minuteOfDay,
            startMinute: start.0 * 60 + start.1,
            endMinute: end.0 * 60 + end.1
        )
    }
}
