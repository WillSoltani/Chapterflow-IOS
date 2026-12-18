import Foundation

// MARK: - DailyGoalDay

/// A single day's activity in the seven-day habit view.
///
/// One SERVER day (``ReadingDayClock``): `date` is the instant it starts and
/// every label names it in `labelTimeZone`, the zone the server keys it in, so
/// a bar is always labelled with the day it actually covers.
public struct DailyGoalDay: Sendable {
    public let date: Date
    /// The minutes the server recorded that day, or `nil` when it could not or
    /// would not say. `nil` is unknown, never zero.
    public let minutesRead: Int?
    public let dailyGoal: Int
    /// The server day key (`yyyy-MM-dd`) this bar covers.
    public let dayKey: String?
    /// Whether this bar is the reader's today: the server's current day AND the
    /// device's local date.
    public let isToday: Bool
    /// The zone the labels name the day in.
    public let labelTimeZone: TimeZone

    public init(
        date: Date,
        minutesRead: Int?,
        dailyGoal: Int,
        dayKey: String? = nil,
        isToday: Bool = false,
        labelTimeZone: TimeZone = .current
    ) {
        self.date = date
        self.minutesRead = minutesRead
        self.dailyGoal = dailyGoal
        self.dayKey = dayKey
        self.isToday = isToday
        self.labelTimeZone = labelTimeZone
    }

    // MARK: Derived

    /// Progress fraction (0–1) toward the daily goal for this day; 0 when unknown.
    public var fraction: Double {
        guard dailyGoal > 0, let minutesRead else { return 0 }
        return min(1.0, Double(minutesRead) / Double(dailyGoal))
    }

    public var isGoalMet: Bool { fraction >= 1.0 }
    public var hasActivity: Bool { (minutesRead ?? 0) > 0 }

    /// How the day's bar is drawn.
    public enum BarStyle: Sendable, Equatable {
        /// The server did not say: an outlined track with no fill and a dash.
        case unknown
        /// A recorded day with no reading.
        case empty
        case partial
        case goalMet
    }

    /// The bar's look: a day the server did not report on is drawn as
    /// unknown, never as the empty track of a day with no reading.
    public var barStyle: BarStyle {
        guard minutesRead != nil else { return .unknown }
        if isGoalMet { return .goalMet }
        return hasActivity ? .partial : .empty
    }

    /// Single uppercase initial of the weekday (locale-aware).
    public var dayLabel: String {
        let f = DateFormatter()
        f.dateFormat = "EE"
        f.locale = Locale.current
        f.timeZone = labelTimeZone
        return String(f.string(from: date).prefix(1)).uppercased()
    }

    /// One whole localized sentence per state rather than three clauses glued
    /// together: the previous form assembled "date: N minutes, M minutes to go"
    /// from fragments no translator could reorder, and pluralised by hand.
    ///
    /// `AttributedString(localized:)` rather than `String(localized:)` because
    /// only the attributed form applies grammar agreement to `^[…](inflect:)`.
    public var accessibilityLabel: String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = labelTimeZone
        let day = date.formatted(style)
        guard let minutesRead else {
            return String(localized: "\(day): minutes not available")
        }
        guard hasActivity else {
            return String(localized: "\(day): no reading")
        }
        let sentence: AttributedString = isGoalMet
            ? AttributedString(localized: "\(day): ^[\(minutesRead) minute](inflect: true), goal met")
            : AttributedString(
                localized: "\(day): ^[\(minutesRead) minute](inflect: true), ^[\(dailyGoal - minutesRead) minute](inflect: true) to go"
            )
        return String(sentence.characters)
    }
}

// MARK: - DailyGoalState

/// Why the Daily Goal cannot state a number.
public enum DailyGoalGap: Sendable, Equatable {
    /// The reader turned reading history off; the server records no minutes.
    case historyOff
    /// The server's reading days failed to load, or were not sent at all.
    case notReported
    /// The server's current day (UTC) is not the reader's local date.
    case dayNotAligned
}

/// The computed state for the daily-goal surface.
///
/// Consumed by ``DailyGoalView`` and exposed publicly so widgets (P8.1) and
/// reminders (P9.3) can read `goalFraction` and `nudgeMessage` without
/// coupling to the full model.
public struct DailyGoalState: Sendable {
    public let goalMinutes: Int
    /// Today's recorded minutes, or `nil` when unknown (see ``todayGap``).
    public let todayMinutes: Int?
    /// Last 7 SERVER days ordered oldest → newest; the last is the server's today.
    public let weekActivity: [DailyGoalDay]
    /// Why ``todayMinutes`` is unknown; `nil` when it is known.
    public let todayGap: DailyGoalGap?
    /// Why the week's minutes are unknown; `nil` when they are known.
    public let weekGap: DailyGoalGap?
    /// Whether the device's zone is not UTC, so server days are not the
    /// reader's days and the screen says which days it counts.
    public let daysAreUTC: Bool

    public init(
        goalMinutes: Int,
        todayMinutes: Int?,
        weekActivity: [DailyGoalDay],
        todayGap: DailyGoalGap? = nil,
        weekGap: DailyGoalGap? = nil,
        daysAreUTC: Bool = false
    ) {
        self.goalMinutes = goalMinutes
        self.todayMinutes = todayMinutes
        self.weekActivity = weekActivity
        self.todayGap = todayMinutes == nil ? (todayGap ?? .notReported) : nil
        self.weekGap = weekGap
        self.daysAreUTC = daysAreUTC
    }

    // MARK: Derived

    /// Progress fraction (0–1) toward the goal for today; 0 when unknown.
    public var goalFraction: Double {
        guard goalMinutes > 0, let todayMinutes else { return 0 }
        return min(1.0, Double(todayMinutes) / Double(goalMinutes))
    }

    public var isGoalMet: Bool { goalFraction >= 1.0 }

    /// How today's ring is drawn (V0-02).
    public enum RingStyle: Sendable, Equatable {
        /// Today's minutes are unknown: an outlined, dashed track with no fill,
        /// never the empty track of a measured zero.
        case unknown
        /// A measured fraction (0–1), zero included.
        case progress(Double)
    }

    /// The ring's look. ``goalFraction`` stays 0 for an unknown day (widgets
    /// read it); the ring never draws from it without asking this first.
    public var ringStyle: RingStyle {
        todayMinutes == nil ? .unknown : .progress(goalFraction)
    }

    /// The ring's accessibility value for an unknown day ("Not available"),
    /// never "0 percent" for a day nobody measured; `nil` for a measured day,
    /// whose label already states its percentage.
    public var ringAccessibilityValue: String? {
        ringStyle == .unknown ? String(localized: "Not available") : nil
    }

    public var minutesRemaining: Int {
        max(0, goalMinutes - (todayMinutes ?? 0))
    }

    /// A calm, motivating one-line message. Never guilt-trippy.
    ///
    /// Rendered by `Text(state.nudgeMessage)` and by the widget, both of which
    /// take a `String` verbatim — so these four sentences reached the reader
    /// without ever passing through a catalog.
    public var nudgeMessage: String {
        if let todayGap { return Self.unknownMessage(todayGap) }
        switch goalFraction {
        case 1.0...:
            return String(localized: "Daily goal complete. Great reading today!")
        case 0.5...:
            return String(
                AttributedString(
                    localized: "Halfway there — ^[\(minutesRemaining) more minute](inflect: true) to go."
                ).characters
            )
        case 0.0001...:
            return String(
                AttributedString(
                    // The goal itself stays attributive ("20-minute goal"), which
                    // is number-invariant; only the remaining count agrees.
                    localized: "^[\(minutesRemaining) minute](inflect: true) to your \(goalMinutes)-minute goal."
                ).characters
            )
        default:
            return String(localized: "Open a chapter to start your reading habit for today.")
        }
    }

    /// What the screen says instead of a number it does not have.
    public static func unknownMessage(_ gap: DailyGoalGap) -> String {
        switch gap {
        case .historyOff:
            return String(localized: "Reading history is off, so reading minutes aren't recorded.")
        case .notReported:
            return String(localized: "Your reading minutes couldn't be loaded right now.")
        case .dayNotAligned:
            return String(localized: "Minutes are counted by UTC day, which isn't your date right now.")
        }
    }
}
