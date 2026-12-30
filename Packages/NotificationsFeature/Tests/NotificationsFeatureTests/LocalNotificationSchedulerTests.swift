import Testing
import Foundation
import UserNotifications
import Models
@testable import NotificationsFeature

// MARK: - Test helpers

/// Returns a `Date` for a specific hour/minute using the system calendar (local timezone).
///
/// No timezone override — `Calendar.current` picks the local timezone, so
/// hour/minute comparisons inside the scheduler (which also uses `Calendar.current`)
/// are consistent across all timezones.
private func makeDate(
    year: Int = 2025, month: Int = 6, day: Int = 15,
    hour: Int = 0, minute: Int = 0, second: Int = 0
) -> Date {
    var comps    = DateComponents()
    comps.year   = year
    comps.month  = month
    comps.day    = day
    comps.hour   = hour
    comps.minute = minute
    comps.second = second
    return Calendar.current.date(from: comps) ?? Date.distantPast
}

private func makeCard(
    id: String = "c1",
    dueAt: Date?,
    state: FsrsCardState = .due
) -> FsrsCard {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let dueStr = dueAt.map { iso.string(from: $0) }
    return FsrsCard(
        cardId: id, bookId: "b1", chapterId: "ch1",
        front: "Q", back: "A",
        dueAt: dueStr,
        stability: 1.0, difficulty: 5.0, state: state,
        lastReviewAt: nil, reps: 1, lapses: 0,
        elapsedDays: 1, scheduledDays: 1, retrievability: 0.9
    )
}

private func makeCommitment(
    id: String = "com-1",
    followUpDate: Date,
    status: CommitmentStatus = .active
) -> Commitment {
    Commitment(
        id: id,
        bookId: "b1",
        chapterId: "ch1",
        ifStatement: "I feel stressed",
        thenStatement: "I will read for 10 minutes",
        followUpDate: followUpDate,
        status: status,
        outcome: nil,
        reflection: nil,
        createdAt: makeDate()
    )
}

// MARK: - LocalNotificationScheduler unit tests

@Suite("LocalNotificationScheduler")
@MainActor
struct LocalNotificationSchedulerTests {

    // MARK: - Factory

    func makeScheduler(
        authorized: Bool = true,
        now: Date = makeDate(hour: 10)   // 10:00 by default — well outside quiet hours
    ) -> (LocalNotificationScheduler, SpyNotificationCenter) {
        let spy   = SpyNotificationCenter(authorized: authorized)
        let clock = FixedNotificationClock(now: now)
        let sched = LocalNotificationScheduler(center: spy, clock: clock)
        return (sched, spy)
    }

    // MARK: - Authorization guard

    @Test("skips all scheduling when not authorized")
    func skipsWhenUnauthorized() async {
        let (sched, spy) = makeScheduler(authorized: false)
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: [], commitments: [], readToday: false)
        await sched.reschedule(input: input)
        #expect(spy.addedRequests.isEmpty)
    }

    // MARK: - Daily reading reminder

    @Test("schedules repeating daily reading reminder when enabled")
    func schedulesReadingReminder() async {
        let (sched, spy) = makeScheduler()
        let prefs = NotificationPreferences.fixture(readingReminderEnabled: true, reminderTimeLocal: "20:00")
        let input = LocalSchedulerInput(prefs: prefs, cards: [], commitments: [], readToday: false)

        await sched.reschedule(input: input)

        #expect(spy.hasPending(id: LocalNotificationID.dailyReading))
        let req = spy.addedRequests.first { $0.identifier == LocalNotificationID.dailyReading }
        let trigger = req?.trigger as? UNCalendarNotificationTrigger
        #expect(trigger?.repeats == true)
        #expect(trigger?.dateComponents.hour == 20)
        #expect(trigger?.dateComponents.minute == 0)
    }

    @Test("cancels reading reminder when disabled in prefs")
    func cancelsReadingReminderWhenDisabled() async {
        let (sched, spy) = makeScheduler()
        var prefs = NotificationPreferences.fixtureDefault
        prefs.readingReminderEnabled = false
        let input = LocalSchedulerInput(prefs: prefs, cards: [], commitments: [], readToday: false)

        await sched.reschedule(input: input)

        #expect(!spy.hasPending(id: LocalNotificationID.dailyReading))
        #expect(spy.removedIdentifierBatches.flatMap { $0 }.contains(LocalNotificationID.dailyReading))
    }

    @Test("reschedule replaces previous reading reminder via stable identifier")
    func readingReminderIsIdempotent() async {
        let (sched, spy) = makeScheduler()
        let prefs = NotificationPreferences.fixture(reminderTimeLocal: "20:00")
        let input = LocalSchedulerInput(prefs: prefs, cards: [], commitments: [], readToday: false)

        await sched.reschedule(input: input)
        await sched.reschedule(input: input)

        // Stable id means only one pending request at a time
        #expect(spy.pendingIdentifiers.filter { $0 == LocalNotificationID.dailyReading }.count == 1)
    }

    @Test("adjusts reading reminder time out of quiet hours")
    func adjustsReadingReminderForQuietHours() async {
        let (sched, spy) = makeScheduler()
        let prefs = NotificationPreferences.fixture(
            readingReminderEnabled: true,
            reminderTimeLocal: "23:00",  // falls inside quiet window
            quietHoursEnabled: true,
            quietHoursStart: "22:00",
            quietHoursEnd: "08:00"
        )
        let input = LocalSchedulerInput(prefs: prefs, cards: [], commitments: [], readToday: false)

        await sched.reschedule(input: input)

        let trigger = spy.addedRequests
            .first { $0.identifier == LocalNotificationID.dailyReading }?
            .trigger as? UNCalendarNotificationTrigger
        // Should be pushed to 08:00 (quiet hours end)
        #expect(trigger?.dateComponents.hour == 8)
        #expect(trigger?.dateComponents.minute == 0)
    }

    // MARK: - Streak-at-risk reminder

    @Test("schedules streak-at-risk reminder when not read today and future fire time")
    func schedulesStreakAtRisk() async {
        // 10:00 — 20:00 target is still in the future
        let (sched, spy) = makeScheduler(now: makeDate(hour: 10))
        let prefs = NotificationPreferences.fixture(streakReminderEnabled: true)
        let input = LocalSchedulerInput(prefs: prefs, cards: [], commitments: [], readToday: false, confirmedStreak: 4)

        await sched.reschedule(input: input)

        #expect(spy.hasPending(id: LocalNotificationID.streakAtRisk))
        let request = spy.addedRequests.first { $0.identifier == LocalNotificationID.streakAtRisk }
        let trigger = request?.trigger as? UNCalendarNotificationTrigger
        #expect(trigger?.repeats == false)
        #expect(trigger?.dateComponents.hour == 20)
        #expect(request?.content.body == "Pass a chapter quiz today to keep your streak alive.")
    }

    @Test("cancels streak-at-risk reminder when readToday is true")
    func cancelsStreakAtRiskWhenRead() async {
        let (sched, spy) = makeScheduler(now: makeDate(hour: 10))
        let prefs = NotificationPreferences.fixture(streakReminderEnabled: true)
        let input = LocalSchedulerInput(prefs: prefs, cards: [], commitments: [], readToday: true)

        await sched.reschedule(input: input)

        #expect(!spy.hasPending(id: LocalNotificationID.streakAtRisk))
        #expect(spy.removedIdentifierBatches.flatMap { $0 }.contains(LocalNotificationID.streakAtRisk))
    }

    @Test("does not schedule streak-at-risk when fire time already passed today")
    func skipsStreakAtRiskWhenPast() async {
        // 21:00 — the 20:00 fire time is already in the past
        let (sched, spy) = makeScheduler(now: makeDate(hour: 21))
        let prefs = NotificationPreferences.fixture(streakReminderEnabled: true)
        let input = LocalSchedulerInput(prefs: prefs, cards: [], commitments: [], readToday: false)

        await sched.reschedule(input: input)

        #expect(!spy.hasPending(id: LocalNotificationID.streakAtRisk))
    }

    @Test("cancelAtRiskReminder removes the streak-at-risk request")
    func cancelAtRiskAPI() async {
        let (sched, spy) = makeScheduler(now: makeDate(hour: 10))
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: [], commitments: [], readToday: false, confirmedStreak: 4)
        await sched.reschedule(input: input)
        #expect(spy.hasPending(id: LocalNotificationID.streakAtRisk))

        await sched.cancelAtRiskReminder()

        #expect(!spy.hasPending(id: LocalNotificationID.streakAtRisk))
    }

    @Test("a streak the server never confirmed, or a confirmed zero, is never warned about (CL-096)")
    func streakAtRiskIsNeverScheduledWithoutAConfirmedStreak() async {
        let prefs = NotificationPreferences.fixture(streakReminderEnabled: true)
        for unconfirmed in [nil, 0] as [Int?] {
            // 10:00, nothing read yet: every other condition for the reminder holds.
            let (sched, spy) = makeScheduler(now: makeDate(hour: 10))
            await sched.reschedule(input: LocalSchedulerInput(
                prefs: prefs, cards: [], commitments: [], readToday: false, confirmedStreak: 4
            ))
            #expect(spy.hasPending(id: LocalNotificationID.streakAtRisk))

            // The next reschedule cannot confirm the streak: the pending claim goes.
            await sched.reschedule(input: LocalSchedulerInput(
                prefs: prefs, cards: [], commitments: [], readToday: false, confirmedStreak: unconfirmed
            ))
            #expect(!spy.hasPending(id: LocalNotificationID.streakAtRisk), "streak \(String(describing: unconfirmed))")
            #expect(spy.removedIdentifierBatches.flatMap { $0 }.contains(LocalNotificationID.streakAtRisk))
            #expect(spy.addedRequests.filter { $0.identifier == LocalNotificationID.streakAtRisk }.count == 1)
        }
    }

    @Test("cancels streak-at-risk when pref disabled")
    func streakAtRiskDisabledByPref() async {
        let (sched, spy) = makeScheduler(now: makeDate(hour: 10))
        var prefs = NotificationPreferences.fixtureDefault
        prefs.streakReminderEnabled = false
        let input = LocalSchedulerInput(prefs: prefs, cards: [], commitments: [], readToday: false)

        await sched.reschedule(input: input)

        #expect(!spy.hasPending(id: LocalNotificationID.streakAtRisk))
    }

    // MARK: - Review-due reminder

    @Test("schedules review-due reminder for next future due card")
    func schedulesReviewDue() async {
        let now      = makeDate(hour: 10)
        let tomorrow = makeDate(day: 16, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        let cards = [makeCard(id: "c1", dueAt: tomorrow)]
        let prefs = NotificationPreferences.fixture(reviewReminderEnabled: true)
        let input = LocalSchedulerInput(prefs: prefs, cards: cards, commitments: [], readToday: false)

        await sched.reschedule(input: input)

        #expect(spy.hasPending(id: LocalNotificationID.reviewDue))
        let trigger = spy.addedRequests
            .first { $0.identifier == LocalNotificationID.reviewDue }?
            .trigger as? UNCalendarNotificationTrigger
        #expect(trigger?.repeats == false)
        // Trigger should target tomorrow's date
        let cal = Calendar.current
        let triggerDate = trigger.flatMap { cal.date(from: $0.dateComponents) }
        #expect(triggerDate.map { cal.isDate($0, inSameDayAs: tomorrow) } == true)
    }

    @Test("cancels review-due reminder when no future cards")
    func cancelsReviewDueWhenNoCards() async {
        let now  = makeDate(hour: 10)
        let past = makeDate(day: 14, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        // Only a past-due card (already overdue — should still have been picked up by the user)
        let cards = [makeCard(id: "c1", dueAt: past)]
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: cards, commitments: [], readToday: false)

        await sched.reschedule(input: input)

        #expect(!spy.hasPending(id: LocalNotificationID.reviewDue))
    }

    @Test("cancelReviewReminder removes the review-due request")
    func cancelReviewAPI() async {
        let now      = makeDate(hour: 10)
        let tomorrow = makeDate(day: 16, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        let cards = [makeCard(id: "c1", dueAt: tomorrow)]
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: cards, commitments: [], readToday: false)
        await sched.reschedule(input: input)

        await sched.cancelReviewReminder()

        #expect(!spy.hasPending(id: LocalNotificationID.reviewDue))
    }

    @Test("cancels review-due when pref disabled")
    func reviewDueDisabledByPref() async {
        let tomorrow = makeDate(day: 16, hour: 9)
        let (sched, spy) = makeScheduler(now: makeDate(hour: 10))
        var prefs = NotificationPreferences.fixtureDefault
        prefs.reviewReminderEnabled = false
        let input = LocalSchedulerInput(prefs: prefs, cards: [makeCard(dueAt: tomorrow)], commitments: [], readToday: false)

        await sched.reschedule(input: input)

        #expect(!spy.hasPending(id: LocalNotificationID.reviewDue))
    }

    @Test("selects the earliest future due date across multiple cards")
    func picksEarliestDueCard() async {
        let now       = makeDate(hour: 10)
        let tomorrow  = makeDate(day: 16, hour: 9)
        let nextWeek  = makeDate(day: 22, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        let cards = [makeCard(id: "c2", dueAt: nextWeek), makeCard(id: "c1", dueAt: tomorrow)]
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: cards, commitments: [], readToday: false)

        await sched.reschedule(input: input)

        let trigger = spy.addedRequests
            .first { $0.identifier == LocalNotificationID.reviewDue }?
            .trigger as? UNCalendarNotificationTrigger
        let cal = Calendar.current
        let triggerDate = trigger.flatMap { cal.date(from: $0.dateComponents) }
        #expect(triggerDate.map { cal.isDate($0, inSameDayAs: tomorrow) } == true)
    }

    // MARK: - Commitment reminders

    @Test("schedules commitment follow-up for each active future commitment")
    func schedulesCommitmentFollowup() async {
        let now      = makeDate(hour: 10)
        let followUp = makeDate(day: 18, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        let commitment = makeCommitment(id: "com-1", followUpDate: followUp)
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: [], commitments: [commitment], readToday: false)

        await sched.reschedule(input: input)

        #expect(spy.hasPending(id: "cf.local.commitment.com-1"))
    }

    @Test("does not schedule commitment follow-up for past dates")
    func skipsExpiredCommitment() async {
        let now      = makeDate(hour: 10)
        let past     = makeDate(day: 14, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        let commitment = makeCommitment(id: "com-past", followUpDate: past)
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: [], commitments: [commitment], readToday: false)

        await sched.reschedule(input: input)

        #expect(!spy.hasPending(id: "cf.local.commitment.com-past"))
    }

    @Test("does not schedule commitment follow-up for done commitments")
    func skipsDoneCommitment() async {
        let now      = makeDate(hour: 10)
        let followUp = makeDate(day: 18, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        let commitment = makeCommitment(id: "com-done", followUpDate: followUp, status: .done)
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: [], commitments: [commitment], readToday: false)

        await sched.reschedule(input: input)

        #expect(!spy.hasPending(id: "cf.local.commitment.com-done"))
    }

    @Test("cancelCommitmentReminder removes only the target commitment")
    func cancelCommitmentAPI() async {
        let now  = makeDate(hour: 10)
        let f1   = makeDate(day: 17, hour: 9)
        let f2   = makeDate(day: 18, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        let c1 = makeCommitment(id: "com-1", followUpDate: f1)
        let c2 = makeCommitment(id: "com-2", followUpDate: f2)
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: [], commitments: [c1, c2], readToday: false)
        await sched.reschedule(input: input)

        await sched.cancelCommitmentReminder(id: "com-1")

        #expect(!spy.hasPending(id: "cf.local.commitment.com-1"))
        #expect(spy.hasPending(id: "cf.local.commitment.com-2"))
    }

    // MARK: - Quiet hours helpers (unit-testable pure functions)

    @Test("isMinuteInQuietHours — non-midnight range returns true inside window")
    func quietHoursNonMidnight_Inside() {
        let (sched, _) = makeScheduler()
        // 09:00–17:00, check 12:00 → inside
        #expect(sched.isMinuteInQuietHours(12 * 60, start: (9, 0), end: (17, 0)))
    }

    @Test("isMinuteInQuietHours — non-midnight range returns false outside window")
    func quietHoursNonMidnight_Outside() {
        let (sched, _) = makeScheduler()
        #expect(!sched.isMinuteInQuietHours(18 * 60, start: (9, 0), end: (17, 0)))
    }

    @Test("isMinuteInQuietHours — midnight-spanning range returns true late at night")
    func quietHoursMidnight_LateNight() {
        let (sched, _) = makeScheduler()
        // 22:00–08:00, check 23:00 → inside
        #expect(sched.isMinuteInQuietHours(23 * 60, start: (22, 0), end: (8, 0)))
    }

    @Test("isMinuteInQuietHours — midnight-spanning range returns true early morning")
    func quietHoursMidnight_EarlyMorning() {
        let (sched, _) = makeScheduler()
        // 22:00–08:00, check 07:00 → inside
        #expect(sched.isMinuteInQuietHours(7 * 60, start: (22, 0), end: (8, 0)))
    }

    @Test("isMinuteInQuietHours — midnight-spanning range returns false at midday")
    func quietHoursMidnight_Midday() {
        let (sched, _) = makeScheduler()
        // 22:00–08:00, check 12:00 → outside
        #expect(!sched.isMinuteInQuietHours(12 * 60, start: (22, 0), end: (8, 0)))
    }

    @Test("adjustForQuietHours — does nothing when disabled")
    func adjustDisabled() {
        let (sched, _) = makeScheduler()
        var prefs = NotificationPreferences.fixtureDefault
        prefs.quietHoursEnabled = false
        let date = makeDate(hour: 23)
        #expect(sched.adjustForQuietHours(date, prefs: prefs, cal: .current) == date)
    }

    @Test("adjustForQuietHours — pushes midnight-window time to quietHoursEnd")
    func adjustMidnightWindow() {
        let (sched, _) = makeScheduler()
        let prefs = NotificationPreferences.fixture(
            quietHoursEnabled: true,
            quietHoursStart: "22:00",
            quietHoursEnd: "08:00"
        )
        let date = makeDate(hour: 23, minute: 30)  // falls inside 22:00–08:00 window

        let adjusted = sched.adjustForQuietHours(date, prefs: prefs, cal: .current)

        let comps = Calendar.current.dateComponents([.hour, .minute], from: adjusted)
        #expect(comps.hour == 8)
        #expect(comps.minute == 0)
    }

    @Test("adjustForQuietHours — date outside window is unchanged")
    func adjustOutsideWindow() {
        let (sched, _) = makeScheduler()
        let prefs = NotificationPreferences.fixture(
            quietHoursEnabled: true,
            quietHoursStart: "22:00",
            quietHoursEnd: "08:00"
        )
        let date = makeDate(hour: 14)   // 14:00 — outside 22:00–08:00
        #expect(sched.adjustForQuietHours(date, prefs: prefs, cal: .current) == date)
    }

    // MARK: - cancelAll

    @Test("cancelAll removes all cf.local.* notifications")
    func cancelAllRemovesOurs() async {
        let now      = makeDate(hour: 10)
        let tomorrow = makeDate(day: 16, hour: 9)
        let followUp = makeDate(day: 17, hour: 9)
        let (sched, spy) = makeScheduler(now: now)
        let commitment = makeCommitment(id: "com-1", followUpDate: followUp)
        let cards = [makeCard(dueAt: tomorrow)]
        let input = LocalSchedulerInput(prefs: .fixtureDefault, cards: cards, commitments: [commitment], readToday: false)
        await sched.reschedule(input: input)

        let beforeCount = spy.pendingIdentifiers.count
        #expect(beforeCount > 0)

        await sched.cancelAll()

        #expect(spy.pendingIdentifiers.isEmpty)
    }

    // MARK: - parseHHMM

    @Test("parseHHMM parses valid time strings")
    func parseHHMM_Valid() {
        let (sched, _) = makeScheduler()
        let result = sched.parseHHMM("20:30")
        #expect(result?.0 == 20)
        #expect(result?.1 == 30)
    }

    @Test("parseHHMM returns nil for bad format")
    func parseHHMM_Invalid() {
        let (sched, _) = makeScheduler()
        #expect(sched.parseHHMM("25:00") == nil)  // hour out of range
        #expect(sched.parseHHMM("not-a-time") == nil)
        #expect(sched.parseHHMM("") == nil)
    }
}

// MARK: - Categories, quiet hours and copy (W5-NOTIFY-PUSH stage 2)

@Suite("LocalNotificationScheduler — categories, quiet hours, copy")
@MainActor
struct LocalNotificationContentTests {

    private func run(
        _ prefs: NotificationPreferences, cards: [FsrsCard] = [], commitments: [Commitment] = []
    ) async -> SpyNotificationCenter {
        let spy = SpyNotificationCenter()
        let scheduler = LocalNotificationScheduler(center: spy, clock: FixedNotificationClock(now: makeDate(hour: 10)))
        await scheduler.reschedule(input: LocalSchedulerInput(
            prefs: prefs, cards: cards, commitments: commitments, readToday: false, confirmedStreak: 3
        ))
        return spy
    }

    private func hourMinute(_ request: UNNotificationRequest?) -> (Int?, Int?) {
        let comps = (request?.trigger as? UNCalendarNotificationTrigger)?.dateComponents
        return (comps?.hour, comps?.minute)
    }

    /// Invariant 21: the matching server type's category, `type` and `route`
    /// (push-payload-core.ts:167-215), so actions and taps behave the same.
    @Test("local requests use the matching server category, type and route")
    func localRequestsUseServerCategories() async {
        let prefs = NotificationPreferences.fixture(
            readingReminderEnabled: true, streakReminderEnabled: true, reviewReminderEnabled: true
        )
        let spy = await run(
            prefs,
            cards: [makeCard(dueAt: makeDate(day: 16, hour: 9))],
            commitments: [makeCommitment(id: "com-9", followUpDate: makeDate(day: 17, hour: 9))]
        )
        let byId = Dictionary(uniqueKeysWithValues: spy.addedRequests.map { ($0.identifier, $0.content) })
        // identifier: [category, type, route]
        let expected: [String: [String?]] = [
            LocalNotificationID.dailyReading: ["READING_REMINDER", "reading_reminder", "chapterflow://home"],
            LocalNotificationID.streakAtRisk: ["STREAK_AT_RISK", "streak_at_risk", "chapterflow://progress/streak"],
            LocalNotificationID.reviewDue: ["CF_REVIEW_DUE", "review_due", nil],
            LocalNotificationID.commitment("com-9"):
                ["COMMITMENT_FOLLOWUP", "commitment_followup", "chapterflow://commitments/com-9"],
        ]
        for (id, row) in expected {
            #expect(byId[id]?.categoryIdentifier == row[0], "\(id)")
            #expect(byId[id]?.userInfo["type"] as? String == row[1], "\(id)")
            #expect(byId[id]?.userInfo["route"] as? String == row[2], "\(id)")
        }
        let registered = Set(PushCategoryTable.registered.map(\.identifier))
        #expect(spy.addedRequests.allSatisfy { registered.contains($0.content.categoryIdentifier) })
    }

    /// W1-BE-INFRA-IAP invariant 7: absent/false flag or a malformed time is no window.
    @Test("quiet hours move nothing unless the flag is true and both times are well-formed HH:MM")
    func quietHoursInForceOnlyWhenEnabledAndWellFormed() async {
        let cases: [NotificationPreferences] = [
            .fixture(readingReminderEnabled: true, reminderTimeLocal: "23:00",
                     quietHoursEnabled: false, quietHoursStart: "22:00", quietHoursEnd: "08:00"),
            .fixture(readingReminderEnabled: true, reminderTimeLocal: "23:00",
                     quietHoursEnabled: true, quietHoursStart: "22:00", quietHoursEnd: "8:00"),
            .fixture(readingReminderEnabled: true, reminderTimeLocal: "23:00",
                     quietHoursEnabled: true, quietHoursStart: nil, quietHoursEnd: "08:00"),
        ]
        for prefs in cases {
            let spy = await run(prefs)
            let reminder = spy.addedRequests.first { $0.identifier == LocalNotificationID.dailyReading }
            let (hour, minute) = hourMinute(reminder)
            #expect(hour == 23 && minute == 0, "moved with quietHoursInForce == false: \(prefs)")
        }
    }

    @Test("a one-shot inside quiet hours moves to the end of the window, midnight-spanning included")
    func oneShotMovesToWindowEnd() async {
        // Streak-at-risk fires at 20:00; 19:30-21:15 moves it to 21:15.
        let evening = await run(.fixture(
            streakReminderEnabled: true, quietHoursEnabled: true, quietHoursStart: "19:30", quietHoursEnd: "21:15"
        ))
        let (hour, minute) = hourMinute(evening.addedRequests.first { $0.identifier == LocalNotificationID.streakAtRisk })
        #expect(hour == 21 && minute == 15)

        // A review due at 23:30 inside 22:00-07:00 moves to 07:00 the next day.
        let due = makeDate(day: 15, hour: 23, minute: 30)
        let overnight = await run(
            .fixture(reviewReminderEnabled: true, quietHoursEnabled: true, quietHoursStart: "22:00", quietHoursEnd: "07:00"),
            cards: [makeCard(dueAt: due)]
        )
        let trigger = overnight.addedRequests.first { $0.identifier == LocalNotificationID.reviewDue }?
            .trigger as? UNCalendarNotificationTrigger
        #expect(trigger?.dateComponents.day == 16)
        #expect(trigger?.dateComponents.hour == 7)
    }

    @Test("the review-due body is a real plural")
    func reviewDueBodyIsPlural() {
        #expect(LocalNotificationScheduler.reviewDueBody(count: 1) == "1 card due for review.")
        #expect(LocalNotificationScheduler.reviewDueBody(count: 3) == "3 cards due for review.")
    }
}
