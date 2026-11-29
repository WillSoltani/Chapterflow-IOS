import Foundation
import Observation
import CoreKit
import Models
import Persistence

/// View model for the daily-goal & habit surface.
///
/// Today's minutes and the seven day bars are the server's `readingDays`
/// (`GET /book/me/dashboard`), read in the server's day-key space by
/// ``ReadingDayClock``. When the server cannot or will not say — history off,
/// the optional read failed, no `readingDays` sent, or its "today" is not the
/// reader's date — the state says UNKNOWN, never zero. No value here is read
/// from a `DashboardResponse` adapter placeholder.
///
/// The user's goal is read from and written to ``DailyGoalStore``, the
/// account-scoped store the session graph built. Changing it with
/// ``setGoal(_:)`` rebuilds the loaded state without a round-trip.
///
/// Bound to the scope's ``SessionWorkPermit``: once the scope ends, a load
/// commits nothing and a goal change changes and publishes nothing. The
/// session owner also ends this model directly (``endScope()``), before the
/// permit closes, so a goal write still queued cannot land in between.
@Observable
@MainActor
public final class DailyGoalModel {

    // MARK: Load state

    public enum LoadState {
        case loading
        case loaded(DailyGoalState)
        case error(AppError)
    }

    // MARK: Public state

    public private(set) var loadState: LoadState = .loading
    public private(set) var isRefreshing = false

    /// The current goal in minutes, live-reflected from ``DailyGoalStore``.
    public var goalMinutes: Int { store.dailyGoalMinutes }

    // MARK: Dependencies

    private let repository: EngagementRepository
    private let store: DailyGoalStore

    /// Where a goal change is published. Production composes
    /// `SharedStateWriter.shared` — one process, one App Group, one erase seal
    /// — and it is named here rather than reached for so a test can observe the
    /// publish without writing the device's real group.
    private let sharedState: any SharedAppStatePublishing
    private let workPermit: SessionWorkPermit
    private let readingDayClock: ReadingDayClock

    // MARK: What the server last said (for instant goal-change re-render)

    /// `nil` until a load committed; then the server's answer, whose reading
    /// record may itself be `nil` (the body said nothing), withheld, or older
    /// than today (a cached answer).
    private var loaded: Loaded?

    private struct Loaded {
        let dashboard: Dashboard
    }

    /// Closed for good by ``endScope()``.
    ///
    /// The scope's permit is not enough on its own: on the authoritative
    /// signed-out and account-replacement paths the session owner ends this
    /// model several awaits BEFORE the permit is invalidated. A goal write
    /// still queued on the App Group writer would commit in that gap, after
    /// the account's surfaces were withdrawn, so the write commits under this
    /// window as well as the permit.
    private let ownerWindow = SessionWorkPermit()

    private let loadSlot = TaskSlot()
    /// The goal's App Group write, retained: a newer goal change cancels one
    /// that has not started, so the group never ends on an older goal.
    private let goalWriteSlot = TaskSlot()

    // MARK: Init

    public init(
        repository: EngagementRepository,
        store: DailyGoalStore = .shared,
        sharedState: any SharedAppStatePublishing = SharedStateWriter.shared,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        readingDayClock: ReadingDayClock = .system
    ) {
        self.repository = repository
        self.store = store
        self.sharedState = sharedState
        self.workPermit = workPermit
        self.readingDayClock = readingDayClock
    }
    // MARK: - Intents

    public func load() {
        switch loadState {
        case .loaded:
            return
        case .loading:
            break
        case .error:
            // Try Again: a failed load is retried, not ignored.
            guard (try? workPermit.begin()) != nil else { return }
            loadState = .loading
        }
        beginLoad()
    }

    /// The screen appeared.
    ///
    /// This model is session-owned and outlives any one visit, so an answer it
    /// already holds is re-stated against the current clock at once — a day
    /// after the one the server answered on reads unknown, never as today —
    /// and then re-read through the repository's TTL (no request inside it).
    public func appear() {
        guard loaded != nil else { return load() }
        guard (try? workPermit.begin()) != nil else { return }
        rebuildState()
        beginLoad()
    }

    public func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await performFetch(forceRefresh: true)
    }

    /// Persists a new goal and immediately updates the displayed state.
    ///
    /// Also publishes the goal to the App Group so widgets reflect it without a
    /// full refresh — the goal ONLY, plus today's minutes when this scope
    /// measured them. An unloaded model, or one whose server withheld today,
    /// publishes no progress at all rather than a zero it never measured.
    public func setGoal(_ minutes: Int) {
        // The scope ended: this account's goal is no longer this screen's to change.
        guard let ticket = try? workPermit.begin(),
              let ownerTicket = try? ownerWindow.begin() else { return }
        store.dailyGoalMinutes = minutes
        rebuildState()
        let measured = measuredTodayMinutes()
        // Checked when the writer flushes, not now: the write lands only while
        // this model has not been ended AND the scope's permit is open.
        let seal = WindowedWriteSeal(
            session: SessionPermitWriteSeal(permit: workPermit, ticket: ticket),
            window: SessionPermitWriteSeal(permit: ownerWindow, ticket: ownerTicket)
        )
        goalWriteSlot.start { [sharedState] in
            // Superseded by a newer goal change before it could run.
            guard !Task.isCancelled else { return }
            await sharedState.updateGoalState(goalMinutes: minutes, progressMinutes: measured, seal: seal)
        }
    }

    /// Ends this model with its session scope: a goal change afterwards
    /// changes nothing, and a goal write already queued commits nothing.
    ///
    /// Called by the session owner before the scope's permit closes. Final:
    /// the next scope gets a new model.
    public func endScope() {
        ownerWindow.invalidate()
    }

    // MARK: - Exposed for widgets / reminders

    /// Returns the latest ``DailyGoalState`` without triggering a network fetch.
    ///
    /// Widgets and reminders can call this synchronously after the model has
    /// been loaded once; they should otherwise read directly from ``DailyGoalStore``.
    public var currentState: DailyGoalState? {
        if case .loaded(let s) = loadState { return s }
        return nil
    }

    // MARK: - Private

    private func beginLoad() {
        loadSlot.start { [weak self] in
            await self?.performFetch(forceRefresh: false)
        }
    }

    private func performFetch(forceRefresh: Bool) async {
        guard let ticket = try? workPermit.begin() else { return }
        do {
            let dashboard = try await repository.fetchDashboard(forceRefresh: forceRefresh)
            // An answer that lands after the scope ended is not this screen's.
            guard (try? workPermit.validate(ticket)) != nil else { return }
            loaded = Loaded(dashboard: dashboard)
            rebuildState()
        } catch {
            guard (try? workPermit.validate(ticket)) != nil else { return }
            // A superseded load, including a cancelled request
            // (`URLError.cancelled`), is not a failure the reader should see (V4-02).
            if error.isCancellation { return }
            if case .loaded = loadState { return }
            loadState = .error(error as? AppError
                ?? .server(code: "unknown", message: error.localizedDescription, requestId: nil))
        }
    }

    /// Today's minutes as this scope measured them and the App Group may state
    /// them, or `nil` when unloaded or unknown (``publishableTodayMinutes(in:clock:)``).
    private func measuredTodayMinutes() -> Int? {
        guard let loaded else { return nil }
        return Self.publishableTodayMinutes(in: loaded.dashboard, clock: readingDayClock)
    }

    /// Today's minutes as the App Group may state them, or `nil` (V4-05): the
    /// one rule both publishers apply (`setGoal` and the repository's snapshot).
    ///
    /// The widget states minutes only while `shared.lastUpdated` is on the
    /// device's current calendar day. That is exact only when the minutes
    /// belong to that same day and that day ends when their reading day ends,
    /// so they are known here only when (1) ``todayMinutes(in:clock:)`` knows
    /// them, (2) their reading day is the device's current date, and (3) the
    /// device zone is the reading-day zone: the same UTC offset now and at the
    /// end of the device's day. The reading-day zone is the body's
    /// `readingDayTimezone`, or ``ReadingDayClock/serverTimeZone`` for the UTC
    /// interim. Anything else publishes unknown, never a number for another day.
    nonisolated static func publishableTodayMinutes(in dashboard: Dashboard, clock: ReadingDayClock) -> Int? {
        guard let minutes = todayMinutes(in: dashboard, clock: clock) else { return nil }
        let instant = clock.now()
        let device = clock.deviceTimeZone()
        let readingDay: (key: String, zone: TimeZone?)
        if dashboard.isZoneBucketed {
            guard let day = ReaderDay(dashboard) else { return nil }
            readingDay = (day.today, day.zone)
        } else {
            readingDay = (clock.today(at: instant).serverKey, ReadingDayClock.serverTimeZone)
        }
        guard let zone = readingDay.zone,
              ReadingDayClock.dayKey(for: instant, in: device) == readingDay.key else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = device
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: instant)) else {
            return nil
        }
        let dayEnd = nextDay.addingTimeInterval(-1)
        guard device.secondsFromGMT(for: instant) == zone.secondsFromGMT(for: instant),
              device.secondsFromGMT(for: dayEnd) == zone.secondsFromGMT(for: dayEnd) else { return nil }
        return minutes
    }

    /// Today's minutes for `dashboard`, or `nil` when unknown — the one answer
    /// the screen and the App Group publish share. A zone-bucketed body answers
    /// with its own `todayReadingMinutes` while its `readingDayToday` is still the
    /// date in its zone (H6, invariant 47); a body without `readingDayTimezone`
    /// keeps W0-ENGAGE02's UTC interim (``ReadingDayClock``).
    nonisolated static func todayMinutes(in dashboard: Dashboard, clock: ReadingDayClock) -> Int? {
        guard dashboard.isZoneBucketed else { return clock.today().minutes(in: dashboard) }
        guard let day = ReaderDay(dashboard), day.isCurrent(at: clock.now()) else { return nil }
        return dashboard.todayReadingMinutes
    }

    private func rebuildState() {
        guard let loaded else { return }
        loadState = .loaded(Self.state(
            goal: store.dailyGoalMinutes,
            dashboard: loaded.dashboard,
            clock: readingDayClock
        ))
    }

    /// The whole screen state from what the server said, in its key space.
    ///
    /// A day after the one the server answered on is unknown, not "no
    /// reading": offline, a cached answer says nothing about later days.
    static func state(goal: Int, dashboard: Dashboard, clock: ReadingDayClock) -> DailyGoalState {
        if dashboard.isZoneBucketed { return readerDayState(goal: goal, dashboard: dashboard, clock: clock) }
        let instant = clock.now()
        let today = clock.today(at: instant)
        let week = clock.serverDays(count: 7, at: instant).map { day in
            DailyGoalDay(
                date: day.start,
                minutesRead: dashboard.recordedMinutes(onDayKey: day.key),
                dailyGoal: goal,
                dayKey: day.key,
                isToday: day.key == today.serverKey && today.isDeviceDay,
                labelTimeZone: ReadingDayClock.serverTimeZone
            )
        }
        var weekGap: DailyGoalGap? = switch dashboard.readingHistory {
        case .recorded: nil
        case .withheld(.historyOff): .historyOff
        case .withheld(.readFailed), nil: .notReported
        }
        if weekGap == nil, week.allSatisfy({ $0.minutesRead == nil }) { weekGap = .notReported }
        return DailyGoalState(
            goalMinutes: goal,
            todayMinutes: today.minutes(in: dashboard),
            weekActivity: week,
            // Known history, reader's day, still no number: the answer predates today.
            todayGap: weekGap ?? (today.isDeviceDay ? .notReported : .dayNotAligned),
            weekGap: weekGap,
            daysAreUTC: clock.deviceTimeZone().secondsFromGMT(for: instant) != 0
        )
    }
}

// MARK: - The reader's own day (H6, OD-29, invariant 47)

extension DailyGoalModel {
    /// The state for a body the server bucketed by the reader's zone: today is
    /// its `readingDayToday`, the bars are the seven dates ending there read from
    /// `readingDays` by those keys, and today's minutes are its
    /// `todayReadingMinutes`. Labels name the server's own date strings; no zone
    /// is compared with the one the app sent (`Intl` may rename it).
    ///
    /// A cached answer whose `readingDayToday` is no longer the date in that
    /// zone says nothing about today, which is then unknown.
    static func readerDayState(goal: Int, dashboard: Dashboard, clock: ReadingDayClock) -> DailyGoalState {
        let historyGap: DailyGoalGap? = switch dashboard.readingHistory {
        case .recorded: nil
        case .withheld(.historyOff): .historyOff
        case .withheld(.readFailed), nil: .notReported
        }
        guard let day = ReaderDay(dashboard) else {
            // Zone-bucketed with no usable date: nothing can be placed on a day.
            return DailyGoalState(goalMinutes: goal, todayMinutes: nil, weekActivity: [], todayGap: historyGap, weekGap: .notReported)
        }
        let isCurrent = day.isCurrent(at: clock.now())
        let week = day.days(count: 7).map { entry in
            let isTodayKey = entry.key == day.today
            return DailyGoalDay(
                date: entry.start,
                minutesRead: isTodayKey ? dashboard.todayReadingMinutes : dashboard.readingHistory?.minutes(onDayKey: entry.key),
                dailyGoal: goal,
                dayKey: entry.key,
                isToday: isTodayKey && isCurrent,
                labelTimeZone: ReaderDay.keyTimeZone
            )
        }
        var weekGap = historyGap
        if weekGap == nil, week.allSatisfy({ $0.minutesRead == nil }) { weekGap = .notReported }
        return DailyGoalState(
            goalMinutes: goal,
            todayMinutes: isCurrent ? dashboard.todayReadingMinutes : nil,
            weekActivity: week,
            todayGap: historyGap ?? .notReported,
            weekGap: weekGap,
            daysAreUTC: false
        )
    }
}

/// The server's today in the reader's zone, from a zone-bucketed dashboard.
struct ReaderDay {
    /// Day keys are calendar dates, so they are stepped and labelled in one fixed
    /// zone: the key's own date, never the device's.
    static let keyTimeZone: TimeZone = .gmt

    /// `readingDayToday`.
    let today: String
    /// `readingDayTimezone` as a zone, or `nil` when this device cannot resolve it.
    let zone: TimeZone?
    private let todayStart: Date

    init?(_ dashboard: Dashboard) {
        guard let zoneName = dashboard.readingDayTimezone,
              let today = dashboard.readingDayToday,
              let start = Self.start(ofKey: today) else { return nil }
        self.today = today
        self.zone = TimeZone(identifier: zoneName)
        self.todayStart = start
    }

    /// Whether `readingDayToday` is still the date at `instant` in the server's
    /// zone. A zone this device cannot resolve cannot be checked: `false`.
    func isCurrent(at instant: Date) -> Bool {
        guard let zone else { return false }
        return ReadingDayClock.dayKey(for: instant, in: zone) == today
    }

    /// The `count` dates ending at ``today``, oldest first.
    func days(count: Int) -> [(key: String, start: Date)] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.keyTimeZone
        return (0..<count).reversed().compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: todayStart) else { return nil }
            return (ReadingDayClock.dayKey(for: day, in: Self.keyTimeZone), day)
        }
    }

    /// Midnight of a `yyyy-MM-dd` key in ``keyTimeZone``, or `nil` when it is not one.
    static func start(ofKey key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard key.count == 10, parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = keyTimeZone
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        guard let date = calendar.date(from: components),
              ReadingDayClock.dayKey(for: date, in: keyTimeZone) == key else { return nil }
        return date
    }
}
