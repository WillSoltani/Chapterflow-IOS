import Foundation
import Models

/// Which reading day the Daily Goal and the App Group snapshot call "today".
///
/// ### The server's key space (CL-046, OD-29 interim)
/// The deployed backend buckets reading minutes by `yyyy-MM-dd` in the server
/// process's zone, which is UTC on Lambda (`me/reading-sessions/route.ts:28-35,59`).
/// So every comparison against `readingDays` happens in THAT key space — never
/// against a device-local date string. When the device's local date is not the
/// server's current day, the server's "today" is not the reader's today, and
/// today's minutes are UNKNOWN rather than shown as the reader's total.
///
/// ``today()`` is the one place this decision is made. W5-SYNC-RESILIENCE moves
/// it onto W2-BE-READING-DAY's `readingDayToday` when that field is deployed.
public struct ReadingDayClock: Sendable {
    /// The zone the deployed server keys reading days in.
    public static let serverTimeZone: TimeZone = .gmt

    public let now: @Sendable () -> Date
    public let deviceTimeZone: @Sendable () -> TimeZone

    public init(
        now: @escaping @Sendable () -> Date,
        deviceTimeZone: @escaping @Sendable () -> TimeZone
    ) {
        self.now = now
        self.deviceTimeZone = deviceTimeZone
    }

    /// The wall clock and the device's zone.
    public static let system = ReadingDayClock(now: { Date() }, deviceTimeZone: { .current })

    /// THE decision: the server's current day key, and whether the device's
    /// local date is that same day.
    public func today() -> ReadingDayToday {
        today(at: now())
    }

    func today(at instant: Date) -> ReadingDayToday {
        let serverKey = Self.dayKey(for: instant, in: Self.serverTimeZone)
        return ReadingDayToday(
            serverKey: serverKey,
            isDeviceDay: Self.dayKey(for: instant, in: deviceTimeZone()) == serverKey
        )
    }

    /// `yyyy-MM-dd` for `date` in `zone`, Gregorian, POSIX digits.
    static func dayKey(for date: Date, in zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The `count` server days ending at `instant`'s server day, oldest
    /// first: each key with the instant that server day starts, so a label can
    /// name the day it covers in ``serverTimeZone``.
    func serverDays(count: Int, at instant: Date) -> [(key: String, start: Date)] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.serverTimeZone
        let start = calendar.startOfDay(for: instant)
        return (0..<count).reversed().compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: start) else { return nil }
            return (Self.dayKey(for: day, in: Self.serverTimeZone), day)
        }
    }
}

/// The server's current reading day, as ``ReadingDayClock/today()`` decided it.
public struct ReadingDayToday: Sendable, Equatable {
    /// The server's current day key (UTC `yyyy-MM-dd`).
    public let serverKey: String
    /// Whether the device's local date is that same day.
    public let isDeviceDay: Bool

    /// Today's recorded minutes, or `nil` when they are unknown: the server
    /// withheld or did not send its reading days, it answered on an earlier
    /// day (a cached answer), or its "today" is not the reader's.
    public func minutes(in dashboard: Dashboard?) -> Int? {
        guard isDeviceDay else { return nil }
        return dashboard?.recordedMinutes(onDayKey: serverKey)
    }
}
