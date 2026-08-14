import Foundation

// MARK: - DailyGoalDay

/// A single day's activity in the seven-day habit view.
public struct DailyGoalDay: Sendable {
    public let date: Date
    public let minutesRead: Int
    public let dailyGoal: Int

    // MARK: Derived

    /// Progress fraction (0–1) toward the daily goal for this day.
    public var fraction: Double {
        guard dailyGoal > 0 else { return 0 }
        return min(1.0, Double(minutesRead) / Double(dailyGoal))
    }

    public var isGoalMet: Bool { fraction >= 1.0 }
    public var hasActivity: Bool { minutesRead > 0 }

    public var isToday: Bool {
        Calendar.current.isDateInToday(date)
    }

    /// Single uppercase initial of the weekday (locale-aware).
    public var dayLabel: String {
        let f = DateFormatter()
        f.dateFormat = "EE"
        f.locale = Locale.current
        return String(f.string(from: date).prefix(1)).uppercased()
    }

    /// One whole localized sentence per state rather than three clauses glued
    /// together: the previous form assembled "date: N minutes, M minutes to go"
    /// from fragments no translator could reorder, and pluralised by hand.
    ///
    /// `AttributedString(localized:)` rather than `String(localized:)` because
    /// only the attributed form applies grammar agreement to `^[…](inflect:)`.
    public var accessibilityLabel: String {
        let day = date.formatted(date: .abbreviated, time: .omitted)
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

/// The computed state for the daily-goal surface.
///
/// Consumed by ``DailyGoalView`` and exposed publicly so widgets (P8.1) and
/// reminders (P9.3) can read `goalFraction` and `nudgeMessage` without
/// coupling to the full model.
public struct DailyGoalState: Sendable {
    public let goalMinutes: Int
    public let todayMinutes: Int
    /// Last 7 days ordered oldest → newest; index 6 is today.
    public let weekActivity: [DailyGoalDay]

    // MARK: Derived

    /// Progress fraction (0–1) toward the goal for today.
    public var goalFraction: Double {
        guard goalMinutes > 0 else { return 0 }
        return min(1.0, Double(todayMinutes) / Double(goalMinutes))
    }

    public var isGoalMet: Bool { goalFraction >= 1.0 }

    public var minutesRemaining: Int {
        max(0, goalMinutes - todayMinutes)
    }

    /// A calm, motivating one-line message. Never guilt-trippy.
    ///
    /// Rendered by `Text(state.nudgeMessage)` and by the widget, both of which
    /// take a `String` verbatim — so these four sentences reached the reader
    /// without ever passing through a catalog.
    public var nudgeMessage: String {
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
}
