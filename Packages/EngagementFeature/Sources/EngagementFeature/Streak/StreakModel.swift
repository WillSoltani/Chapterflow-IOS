import Foundation
import Observation
import CoreKit
import Models
import Persistence

// MARK: - Milestone constants

let streakMilestoneDays = [7, 14, 30, 60, 100, 365]

// MARK: - HeatmapDay

/// One day of the 30-day reading heatmap, exactly as the server reported it
/// (CL-110).
///
/// Keyed by the server's own `yyyy-MM-dd` string in the zone the server named
/// (`consistencyTimezone`), never re-keyed to the device calendar: a reader in
/// Toronto at 22:30 on 26 September reads a UTC history whose newest day is
/// 27 September, and that day is labelled 27 September.
public struct HeatmapDay: Sendable, Equatable {
    /// The server's day key (`yyyy-MM-dd`), as sent.
    public let dayKey: String
    /// The minutes the server recorded that day, or `nil` when the server's
    /// array did not cover it: no data, which is not "no reading".
    public let minutesRead: Int?
    /// The zone the server named for its dates, kept as the value it sent.
    public let timeZoneIdentifier: String?

    public init(dayKey: String, minutesRead: Int?, timeZoneIdentifier: String? = nil) {
        self.dayKey = dayKey
        self.minutesRead = minutesRead
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    /// Whether the server reported this day at all.
    public var isCovered: Bool { minutesRead != nil }

    public var hasActivity: Bool { (minutesRead ?? 0) > 0 }

    /// Heat intensity 0–1 (capped at 60 minutes = full intensity).
    public var intensity: Double {
        guard let minutesRead, minutesRead > 0 else { return 0 }
        return min(1.0, Double(minutesRead) / 60.0)
    }

    /// The server's calendar date for this cell, formatted for reading. The key
    /// is parsed and formatted in ONE fixed zone, so the date shown is the
    /// server's date whatever zone the device is in; the zone it belongs to is
    /// ``timeZoneIdentifier``. An unparseable key is shown as sent.
    public var dateLabel: String {
        guard let parts = Self.components(of: dayKey), let date = Self.keyCalendar.date(from: parts) else {
            return dayKey
        }
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = Self.keyCalendar.timeZone
        return date.formatted(style)
    }

    /// One whole localized sentence per state. A recorded zero and a day the
    /// server did not cover are different facts and are spoken differently.
    public var accessibilityLabel: String {
        let day = dateLabel
        guard let minutesRead else {
            return String(localized: "\(day): no data")
        }
        guard minutesRead > 0 else {
            return String(localized: "\(day): no reading recorded")
        }
        return String(AttributedString(localized: "\(day): ^[\(minutesRead) minute](inflect: true)").characters)
    }

    // MARK: Day-key arithmetic (calendar dates, not instants)

    /// Gregorian in a fixed zone, used ONLY to step between calendar dates
    /// and to print one: never to decide which day "today" is.
    static let keyCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    static func components(of key: String) -> DateComponents? {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        let components = DateComponents(year: year, month: month, day: day)
        // Round-trip: "2026-02-30" is not a date.
        guard let date = keyCalendar.date(from: components),
              keyCalendar.dateComponents([.year, .month, .day], from: date) == components else { return nil }
        return components
    }

    /// The `count` consecutive day keys ending at `newest`, oldest first.
    static func window(endingAt newest: String, count: Int) -> [String] {
        guard let end = components(of: newest).flatMap({ keyCalendar.date(from: $0) }) else { return [] }
        return (0..<count).reversed().compactMap { offset in
            guard let day = keyCalendar.date(byAdding: .day, value: -offset, to: end) else { return nil }
            let c = keyCalendar.dateComponents([.year, .month, .day], from: day)
            return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        }
    }
}

// MARK: - StreakModel

/// View model for the streak screen.
///
/// Loads streak data from ``EngagementRepository``, derives heatmap and milestone
/// state, detects the "at-risk" condition late in the day, and fires a one-per-day
/// celebration through ``CelebrationPresenter`` when the user's first daily activity
/// arrives.
@Observable
@MainActor
public final class StreakModel {

    // MARK: Nested types

    public enum LoadState {
        case loading
        case loaded(StreakState)
        case error(AppError)
    }

    // MARK: Public state

    public private(set) var loadState: LoadState = .loading
    public private(set) var isRefreshing = false
    /// How fresh the loaded streak is (V2-06, as ``BadgesModel``): a cache
    /// answer is "As of" the time the server answered it.
    public private(set) var freshness: EngagementFreshness?
    /// Set when a refresh after a successful load failed; the loaded streak stays.
    public private(set) var refreshFailure: AppError?

    // MARK: Dependencies

    private let repository: EngagementRepository
    private let celebrationPresenter: CelebrationPresenter
    private let userDefaults: UserDefaults
    /// THIS account's store for the once-per-day celebration guard. `nil` —
    /// previews and unit tests — falls back to ``userDefaults`` under the
    /// historical process-global key, which is exactly what production must
    /// not use: one account's celebration would suppress the next account's
    /// milestone on the same day (CL-045, invariant 12).
    private let celebrationDayStore: KeyValueStore?

    /// The session boundary this model's state belongs to.
    ///
    /// A streak fetch can still be in flight when the account's scope ends. The
    /// permit is what stops that answer from landing in this model's state and,
    /// through ``activityHook``, on the lock screen of whoever signed in next —
    /// the EXT-02 lesson: work measured against one session never publishes
    /// into another.
    private let workPermit: SessionWorkPermit

    // MARK: Internal state

    private let loadSlot = TaskSlot()

    /// Set once, by ``endScope()``, and never cleared.
    ///
    /// The permit alone is not enough: the session owner ends this model —
    /// withdrawing the countdown — several awaits BEFORE the scope's permit is
    /// invalidated on the authoritative signed-out and account-replacement
    /// paths. A streak answer landing in that gap would commit under a permit
    /// that is still valid and put the ended account's countdown straight back
    /// on the lock screen (invariant 10). Every commit checks this too.
    @ObservationIgnored private var hasEnded = false

    /// Wall-clock seam (the NET-02 pattern). Production reads the real clock;
    /// tests drive it so "past 8 pm, before midnight" is a fact rather than a
    /// property of when the suite happened to run.
    @ObservationIgnored var now: @Sendable () -> Date = Date.init

    /// The lock-screen countdown that OBSERVES this model (WP-LIVEACTIVITY-01).
    ///
    /// Observation only: it is handed the streak truth this model already
    /// loaded and never asked for one. Replacing it with a hook whose surface
    /// has no presenter — the default before the app target installs one —
    /// changes nothing about streak state.
    @ObservationIgnored public var activityHook = StreakActivityHook(surface: .shared)

    // MARK: Constants

    /// UserDefaults key storing the ISO-8601 date of the last celebration.
    static let celebrationDateKey = "com.chapterflow.streak.lastCelebrationDate"

    /// The same date, in an account's own ``KeyValueStore`` namespace.
    static let accountCelebrationDayKey = "streak.lastCelebrationDate"

    /// Hour-of-day (local) at which the streak is considered "at risk".
    static let atRiskHour = 20

    // MARK: Init

    public init(
        repository: EngagementRepository,
        celebrationPresenter: CelebrationPresenter,
        userDefaults: UserDefaults = .standard,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        celebrationDayStore: KeyValueStore? = nil
    ) {
        self.repository = repository
        self.celebrationPresenter = celebrationPresenter
        self.userDefaults = userDefaults
        self.workPermit = workPermit
        self.celebrationDayStore = celebrationDayStore
    }
    // MARK: - Intents

    public func load() {
        if case .loaded = loadState { return }
        guard let ticket = beginWork() else { return }
        // Try Again: a failed load is retried, not ignored.
        if case .error = loadState {
            guard commitIfLive(ticket, { loadState = .loading }) else { return }
        }
        beginLoad(ticket: ticket)
    }

    public func refresh() async {
        guard let ticket = beginWork() else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await performFetch(forceRefresh: true, ticket: ticket)
    }

    /// Re-states the streak truth on a foreground return, without polling.
    ///
    /// `isAtRisk` and the countdown deadline are functions of the WALL CLOCK,
    /// not of the server's answer: coming back at 9 pm to a streak loaded at
    /// noon changes the truth without changing the data, which is precisely the
    /// moment the lock-screen countdown has something new to say. So this
    /// re-derives locally and asks the repository with `forceRefresh: false` —
    /// inside the streak TTL that is an in-memory read and no request is made
    /// at all. A forced fetch on every foreground would be polling.
    ///
    /// Driven by the session owner (`SessionFeatureModels`), which is the one
    /// thing that knows the scope is still this account's.
    public func refreshForForeground() {
        guard let ticket = beginWork() else { return }
        beginLoad(ticket: ticket)
    }

    /// Ends this model with its session scope: a load in flight is cancelled,
    /// and nothing started before — a pull-to-refresh included — commits
    /// state, fires a celebration or reaches the lock screen afterwards.
    ///
    /// Called by the session owner BEFORE it withdraws the countdown, so no
    /// answer can re-state the ended account after the withdrawal. Final: the
    /// next scope gets a new model.
    public func endScope() {
        hasEnded = true
        loadSlot.cancel()
    }

    // MARK: - Derived state

    /// The heatmap's length: the server's `consistencyLast30` window.
    static let heatmapWindowDays = 30

    /// The 30-day heatmap, oldest first, or empty when there is nothing the
    /// server measured to show (CL-110).
    ///
    /// Drawn only from a `consistencyLast30` ARRAY: `null` (history off) and
    /// absent (the deployed route) both mean the server said nothing, so the
    /// section is hidden rather than filled with 30 "no reading" days. The
    /// window ends at the server's newest date key and steps back by calendar
    /// date; no device clock or calendar decides which cells exist. A day the
    /// array does not cover is "no data" (`minutesRead == nil`), never zero.
    public var heatmapDays: [HeatmapDay] {
        guard case .loaded(let streak) = loadState, let history = streak.consistencyLast30 else { return [] }
        var minutesByKey: [String: Int] = [:]
        for day in history where HeatmapDay.components(of: day.date) != nil {
            minutesByKey[day.date] = max(0, day.minutesRead)
        }
        guard let newest = minutesByKey.keys.max() else { return [] }
        return HeatmapDay.window(endingAt: newest, count: Self.heatmapWindowDays).map { key in
            HeatmapDay(dayKey: key, minutesRead: minutesByKey[key], timeZoneIdentifier: streak.consistencyTimezone)
        }
    }

    /// The zone the heatmap's days belong to, as the server named it, when it
    /// is not the device's zone; `nil` when it is, or when the server named none.
    public func heatmapTimeZoneNote(deviceTimeZone: TimeZone = .current) -> String? {
        guard case .loaded(let streak) = loadState, streak.consistencyLast30 != nil,
              let zone = streak.consistencyTimezone, !zone.isEmpty,
              zone != deviceTimeZone.identifier else { return nil }
        return String(localized: "Days are counted in the \(zone) time zone.")
    }

    /// True when the streak is > 0, no activity has landed today, and it's past 8 pm.
    public var isAtRisk: Bool {
        guard case .loaded(let streak) = loadState,
              streak.currentStreak > 0 else { return false }

        let instant = now()
        let today = Self.iso8601String(from: Calendar.current.startOfDay(for: instant))
        if let lastActivity = streak.lastActivityDate, lastActivity >= today {
            return false // already read today
        }
        let hour = Calendar.current.component(.hour, from: instant)
        return hour >= Self.atRiskHour
    }

    /// The streak truth a lock-screen countdown may state, or `nil` when there
    /// is none to state — not loaded, or a load that failed outright. A claim
    /// is never made from a streak this model could not confirm.
    public var streakActivityTruth: StreakActivityHook.Truth? {
        guard case .loaded(let streak) = loadState else { return nil }
        return StreakActivityHook.Truth(
            streakDays: streak.currentStreak,
            isAtRisk: isAtRisk,
            deadline: Self.nextMidnight(after: now()),
            readToday: serverConfirmsReadingToday
        )
    }

    /// Whether the server confirms a reading on the reader's current day: its
    /// `lastActiveDate` IS today's date key, on a live streak (V0-01).
    ///
    /// The server keys `lastActiveDate` in the zone the app sent with the
    /// activity (the device's, `QuizTypes.swift` `timezone`), so today is the
    /// device's date. "Not at risk" is not this: before 8 pm on a new day, and
    /// at a zero streak, nothing is at risk and nobody has read.
    var serverConfirmsReadingToday: Bool {
        guard case .loaded(let streak) = loadState, streak.currentStreak > 0,
              let lastActivity = streak.lastActivityDate else { return false }
        return lastActivity == Self.iso8601String(from: Calendar.current.startOfDay(for: now()))
    }

    /// Milestones the user has already crossed (derived from server data or currentStreak).
    public var reachedMilestones: [Int] {
        guard case .loaded(let streak) = loadState else { return [] }
        if let fromServer = streak.milestonesReached { return fromServer }
        return streakMilestoneDays.filter { $0 <= streak.currentStreak }
    }

    /// The next milestone the user is working toward, or nil if all are done.
    public var nextMilestone: Int? {
        guard case .loaded(let streak) = loadState else { return nil }
        return streakMilestoneDays.first { $0 > streak.currentStreak }
    }

    /// Progress (0–1) toward the next milestone.
    public var nextMilestoneProgress: Double {
        guard case .loaded(let streak) = loadState,
              let next = nextMilestone else { return 1.0 }
        let previous = reachedMilestones.last ?? 0
        let range = next - previous
        guard range > 0 else { return 1.0 }
        return Double(streak.currentStreak - previous) / Double(range)
    }

    // MARK: - Private load

    /// A ticket for new work, or `nil` once the scope has ended or its permit
    /// has closed.
    private func beginWork() -> UInt64? {
        guard !hasEnded else { return nil }
        return try? workPermit.begin()
    }

    /// Commits `change` atomically with the permit, and only while this model
    /// has not been ended.
    private func commitIfLive(_ ticket: UInt64, _ change: () -> Void) -> Bool {
        guard !hasEnded else { return false }
        return (try? workPermit.commit(ticket, change)) != nil
    }

    private func beginLoad(ticket: UInt64) {
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false, ticket: ticket)
        }
    }

    private func performFetch(forceRefresh: Bool, ticket: UInt64) async {
        guard await fetchIntoState(forceRefresh: forceRefresh, ticket: ticket) else { return }
        // The scope must still be this account's. Otherwise the truth below is
        // about an account that is gone, and stating it would leave the last
        // reader's streak counting down on the next reader's lock screen.
        guard !hasEnded, (try? workPermit.validate(ticket)) != nil else { return }
        // Observation only, and after the state is published: the countdown
        // follows streak truth and never creates it. A load that failed leaves
        // no truth, which withdraws the claim rather than letting a streak
        // nobody can confirm keep counting down (WP-LIVEACTIVITY-01).
        activityHook.observe(streakActivityTruth, at: now())
    }

    /// Fetches the streak and publishes it.
    ///
    /// - Returns: whether state was published. A cancelled task — a re-trigger
    ///   or an account switch — publishes nothing and must not reconcile the
    ///   lock screen either, because the account it would reconcile for is gone.
    private func fetchIntoState(forceRefresh: Bool, ticket: UInt64) async -> Bool {
        do {
            let read = try await repository.readStreak(forceRefresh: forceRefresh)
            let streak = read.value
            // Superseded-state guard: a re-trigger / account switch cancels this
            // task via `loadSlot`. A cancelled task must not publish stale streak
            // state or fire a stale milestone celebration.
            guard !Task.isCancelled else { return false }
            // The commit is atomic with respect to scope teardown, so a streak
            // fetched for an account whose session has ended cannot land here.
            guard commitIfLive(ticket, {
                loadState = .loaded(streak)
                freshness = read.freshness
                refreshFailure = nil
            }) else { return false }
            checkAndFireCelebration(streak)
        } catch let appErr as AppError {
            if case .loaded = loadState { return noteRefreshFailure(appErr, ticket: ticket) }
            guard commitIfLive(ticket, { loadState = .error(appErr) }) else { return false }
        } catch {
            let appError = AppError.server(
                code: "unknown", message: error.localizedDescription, requestId: nil
            )
            if case .loaded = loadState { return noteRefreshFailure(appError, ticket: ticket) }
            guard commitIfLive(ticket, { loadState = .error(appError) }) else { return false }
        }
        return true
    }

    /// A refresh of a loaded streak failed: the streak stays and the screen
    /// says it could not refresh (V2-06). A cancelled task is superseded, not
    /// failed, and says nothing.
    private func noteRefreshFailure(_ error: AppError, ticket: UInt64) -> Bool {
        guard !Task.isCancelled else { return true }
        _ = commitIfLive(ticket) { refreshFailure = error }
        return true
    }

    // MARK: - Celebration guard (once per calendar day)

    /// Fires a streak-increment or milestone celebration at most once per calendar day,
    /// only when the day's first activity has landed.
    private func checkAndFireCelebration(_ streak: StreakState) {
        guard streak.currentStreak > 0 else { return }

        let today = Self.iso8601String(from: Calendar.current.startOfDay(for: now()))

        // Require that the server reports activity today.
        guard let lastActivity = streak.lastActivityDate, lastActivity >= today else { return }

        guard lastCelebrationDay() != today else { return }

        // Record celebration date before presenting to guard against re-entry.
        recordCelebrationDay(today)

        // Both events are enqueued through the presenter, but only a real
        // milestone (a streak multiple) survives the MilestonePolicy gate and
        // is actually presented — a plain daily increment is dropped, so no
        // celebration inflation. The milestone haptic is owned by the
        // celebration layer, not fired here.
        if streakMilestoneDays.contains(streak.currentStreak) {
            celebrationPresenter.enqueue(.streakMilestone(streak: streak.currentStreak))
        } else {
            celebrationPresenter.enqueue(.streakIncrement(newStreak: streak.currentStreak))
        }
        celebrationPresenter.present()
    }

    private func lastCelebrationDay() -> String? {
        guard let celebrationDayStore else { return userDefaults.string(forKey: Self.celebrationDateKey) }
        return celebrationDayStore.value(String.self, forKey: Self.accountCelebrationDayKey)
    }

    private func recordCelebrationDay(_ day: String) {
        guard let celebrationDayStore else { return userDefaults.set(day, forKey: Self.celebrationDateKey) }
        try? celebrationDayStore.set(day, forKey: Self.accountCelebrationDayKey)
    }

    // MARK: - Date utilities

    /// Local midnight after `instant` — the moment the streak resets.
    ///
    /// Added a calendar DAY rather than 24 hours: on a DST boundary those are
    /// different instants, and the wrong one is a countdown that ends an hour
    /// early or an hour late.
    nonisolated static func nextMidnight(after instant: Date) -> Date {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: instant)
        return calendar.date(byAdding: .day, value: 1, to: startOfToday)
            ?? startOfToday.addingTimeInterval(24 * 60 * 60)
    }

    nonisolated static func iso8601String(from date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}
