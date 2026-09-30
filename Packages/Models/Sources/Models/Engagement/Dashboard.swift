/// The user's progress dashboard — an aggregate view of their learning activity.
///
/// Returned by `GET /book/me/dashboard`.
public struct Dashboard: Codable, Sendable {
    public let currentStreak: Int
    public let longestStreak: Int
    public let todayReadingMinutes: Int
    public let weeklyGoalMinutes: Int
    public let weeklyReadMinutes: Int
    public let booksStarted: Int
    public let booksCompleted: Int
    public let flowPoints: Int
    public let tier: String?
    public let tierProgress: Double?
    public let dueReviewCount: Int
    public let continueBook: DashboardBookEntry?
    /// The reading minutes the server recorded, per server day key, or `nil`
    /// when the body said nothing about them.
    ///
    /// This is the ONLY source of reading minutes the deployed route has
    /// (`readingDays`, `me/dashboard/route.ts:131-148`). The counters above
    /// that the web aggregate cannot fill are adapter placeholders; this field
    /// is not — it is what the server sent, or `nil`, or an explicit
    /// ``DashboardReadingHistory/withheld(_:)``.
    public let readingHistory: DashboardReadingHistory?
    /// The server day key (`yyyy-MM-dd`, the server's zone) on which the server
    /// gave ``readingHistory``, stamped by whoever received the answer; `nil`
    /// when nobody did.
    ///
    /// A cached answer is the server's word only about the days it covered: a
    /// day after this one has no row because the server was not asked, not
    /// because nothing was read. Readers of the minutes treat such a day — and
    /// every day of an unstamped record — as unknown.
    public let readingHistoryAsOfDayKey: String?

    public init(
        currentStreak: Int,
        longestStreak: Int,
        todayReadingMinutes: Int,
        weeklyGoalMinutes: Int,
        weeklyReadMinutes: Int,
        booksStarted: Int,
        booksCompleted: Int,
        flowPoints: Int,
        tier: String?,
        tierProgress: Double?,
        dueReviewCount: Int,
        continueBook: DashboardBookEntry?,
        readingHistory: DashboardReadingHistory? = nil,
        readingHistoryAsOfDayKey: String? = nil
    ) {
        self.currentStreak = currentStreak
        self.longestStreak = longestStreak
        self.todayReadingMinutes = todayReadingMinutes
        self.weeklyGoalMinutes = weeklyGoalMinutes
        self.weeklyReadMinutes = weeklyReadMinutes
        self.booksStarted = booksStarted
        self.booksCompleted = booksCompleted
        self.flowPoints = flowPoints
        self.tier = tier
        self.tierProgress = tierProgress
        self.dueReviewCount = dueReviewCount
        self.continueBook = continueBook
        self.readingHistory = readingHistory
        self.readingHistoryAsOfDayKey = readingHistoryAsOfDayKey
    }

    /// This dashboard, stamped as the server's answer on server day `dayKey`.
    public func answered(onDayKey dayKey: String) -> Dashboard {
        Dashboard(
            currentStreak: currentStreak, longestStreak: longestStreak,
            todayReadingMinutes: todayReadingMinutes, weeklyGoalMinutes: weeklyGoalMinutes,
            weeklyReadMinutes: weeklyReadMinutes, booksStarted: booksStarted,
            booksCompleted: booksCompleted, flowPoints: flowPoints, tier: tier,
            tierProgress: tierProgress, dueReviewCount: dueReviewCount, continueBook: continueBook,
            readingHistory: readingHistory, readingHistoryAsOfDayKey: dayKey
        )
    }

    /// Whole minutes the server recorded on server day `dayKey`, or `nil` when
    /// unknown: the server withheld or did not send its reading days, nobody
    /// stamped when it answered, or `dayKey` is after the day it answered on.
    public func recordedMinutes(onDayKey dayKey: String) -> Int? {
        guard let asOf = readingHistoryAsOfDayKey, dayKey <= asOf else { return nil }
        return readingHistory?.minutes(onDayKey: dayKey)
    }
}

/// A lightweight "continue reading" entry on the dashboard.
public struct DashboardBookEntry: Codable, Sendable {
    public let bookId: String
    public let title: String
    public let lastChapterNumber: Int
    public let cover: Cover?

    public init(bookId: String, title: String, lastChapterNumber: Int, cover: Cover?) {
        self.bookId = bookId
        self.title = title
        self.lastChapterNumber = lastChapterNumber
        self.cover = cover
    }
}

/// ## Wire-shape tolerance (contract reconciliation)
/// The deployed `/book/me/dashboard` is the WEB homepage aggregate —
/// `{catalog, entitlement, profile, settings, progress, bookStates,
/// chapterStates, saved, readingDays, badgeAwards, insightPointsBalance,
/// partial, warnings}` — with no `dashboard` key at all. This adapter
/// synthesizes the iOS `Dashboard` from that aggregate: `flowPoints` ←
/// `insightPointsBalance`, `booksStarted` ← the progress-entry count, and
/// `readingHistory` ← `readingDays` read the way the route qualifies it (see
/// ``DashboardReadingHistory``). The counters the aggregate cannot provide
/// (streaks, `todayReadingMinutes`, due reviews, continue-book) are adapter
/// placeholders, 0 or nil. Nothing that states a value to the reader may read
/// them: the Daily Goal and the App Group snapshot read `readingHistory`,
/// `/me/streak` and `/me/reviews?mode=stats`, or say "unknown".
public struct DashboardResponse: Codable, Sendable {
    public let dashboard: Dashboard

    public init(dashboard: Dashboard) {
        self.dashboard = dashboard
    }

    private enum CodingKeys: String, CodingKey {
        case dashboard
        case insightPointsBalance, progress
    }

    private struct ProgressStub: Decodable {
        let bookId: String
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let wrapped = container.decodeFirst(Dashboard.self, keys: [.dashboard]) {
            self.dashboard = wrapped
            return
        }
        let points = container.decodeFirst(Int.self, keys: [.insightPointsBalance]) ?? 0
        let started =
            ((try? container.decodeLossy(ProgressStub.self, forKey: .progress)) ?? []).count
        self.dashboard = Dashboard(
            currentStreak: 0,
            longestStreak: 0,
            todayReadingMinutes: 0,
            weeklyGoalMinutes: 0,
            weeklyReadMinutes: 0,
            booksStarted: started,
            booksCompleted: 0,
            flowPoints: points,
            tier: nil,
            tierProgress: nil,
            dueReviewCount: 0,
            continueBook: nil,
            readingHistory: DashboardReadingHistory.fromAggregate(decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(dashboard, forKey: .dashboard)
    }
}

// MARK: - Reading days (the server's recorded minutes)

/// One row of the deployed aggregate's `readingDays`: the active reading time
/// the server recorded for one server day.
///
/// Wire shape: `_lib/book-metrics-repo.ts:133-159`, type `_lib/types.ts:728-734`
/// (`{userId, dayKey, totalActiveMs, updatedAt, lastActivityAt?}`). `dayKey` is
/// `yyyy-MM-dd` in the server process's zone, which is UTC on Lambda
/// (`me/reading-sessions/route.ts:28-35,59`). Keys this type does not read —
/// including W2-BE-READING-DAY's optional per-row `timezone` — are ignored.
public struct DashboardReadingDay: Codable, Sendable, Equatable {
    public let dayKey: String
    public let totalActiveMs: Double

    public init(dayKey: String, totalActiveMs: Double) {
        self.dayKey = dayKey
        self.totalActiveMs = totalActiveMs
    }
}

/// Why the server could not, or would not, vouch for the reader's minutes.
public enum DashboardReadingHistoryGap: String, Codable, Sendable, Equatable {
    /// `settings.privacy.saveReadingHistory == false`: the route sends `[]`
    /// (`route.ts:124-140`), which is a refusal, not a record of no reading.
    case historyOff
    /// The optional `readingDays` read failed: `warnings` names it and the
    /// route sends `[]` (`route.ts:119`, `dashboard-partial.ts:27-34,60-73`).
    case readFailed
}

/// What the server said about the reader's recorded minutes.
public enum DashboardReadingHistory: Codable, Sendable, Equatable {
    /// Every day the server has a record for. A day with no row is a day the
    /// server recorded no reading on.
    case recorded([DashboardReadingDay])
    /// The server sent no usable days, and said why. Unknown, never zero.
    case withheld(DashboardReadingHistoryGap)

    /// Whole minutes the server recorded on `dayKey`, or `nil` when it could
    /// not say.
    ///
    /// Rounded down (720000 ms → 12), except that any recorded time above zero
    /// is at least one minute, so a short session is never shown as none.
    public func minutes(onDayKey dayKey: String) -> Int? {
        guard case .recorded(let days) = self else { return nil }
        let total = days.lazy.filter { $0.dayKey == dayKey }.reduce(0) { $0 + max(0, $1.totalActiveMs) }
        guard total > 0 else { return 0 }
        return max(1, Int((total / 60_000).rounded(.down)))
    }
}

extension DashboardReadingHistory {
    private enum AggregateKeys: String, CodingKey {
        case readingDays, warnings, partial, settings
    }

    private struct Settings: Decodable {
        struct Privacy: Decodable { let saveReadingHistory: Bool? }
        let privacy: Privacy?
    }

    /// Reads the deployed aggregate's reading days, honouring what the route
    /// says about them (`me/dashboard/route.ts:119-148`).
    ///
    /// - `warnings` names `readingDays` (or `partial` is true with no readable
    ///   `warnings` list) → `.withheld(.readFailed)`.
    /// - `settings.privacy.saveReadingHistory == false` → `.withheld(.historyOff)`.
    ///   `settings: null` is "preference unknown, server default true", exactly
    ///   as the route treats it (`route.ts:129`).
    /// - no `readingDays` key, or rows that do not decode → `nil` (the body
    ///   said nothing trustworthy). Rows are all-or-nothing: dropping one would
    ///   turn a recorded day into a false "no reading".
    static func fromAggregate(_ decoder: any Decoder) -> DashboardReadingHistory? {
        guard let container = try? decoder.container(keyedBy: AggregateKeys.self) else { return nil }
        let warnings = (try? container.decodeIfPresent([String].self, forKey: .warnings)) ?? nil
        let partial = (try? container.decodeIfPresent(Bool.self, forKey: .partial)) ?? nil
        if warnings?.contains("readingDays") == true || (partial == true && warnings == nil) {
            return .withheld(.readFailed)
        }
        let settings = (try? container.decodeIfPresent(Settings.self, forKey: .settings)) ?? nil
        if settings?.privacy?.saveReadingHistory == false {
            return .withheld(.historyOff)
        }
        guard let rows = (try? container.decodeIfPresent([DashboardReadingDay].self, forKey: .readingDays)) ?? nil
        else { return nil }
        return .recorded(rows)
    }
}
