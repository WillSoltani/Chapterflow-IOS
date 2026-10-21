import Foundation
import Testing
@testable import Models

// MARK: - FSRSGrade copy (HINTS)
//
// The server, not the app, schedules a graded card: `_lib/fsrs.ts:74-79` at the
// deployed backend `ef6f6a7ee` returns `Math.max(1, Math.round(...))` DAYS, so a
// sub-day interval is impossible, and an Again on a stable card can be several
// days. The app measures none of it. So a grade's hint may only say how the
// grades compare to each other — never a number, never a unit of time.

@Suite("FSRSGrade copy")
struct FSRSGradeTests {

    /// Any word that would promise a measured interval.
    private static let intervalWords = [
        "second", "minute", "min", "hour", "day", "week", "month", "year", "tomorrow", "today",
    ]

    @Test("no grade hint promises an interval")
    func noGradeHintPromisesAnInterval() {
        for grade in FSRSGrade.allCases {
            let hint = String(localized: grade.intervalHint)
            #expect(!hint.isEmpty, "\(grade) has no hint")
            #expect(
                hint.rangeOfCharacter(from: .decimalDigits) == nil,
                "\(grade) hint \"\(hint)\" states a number"
            )
            #expect(!hint.contains("<") && !hint.contains(">"), "\(grade) hint \"\(hint)\" states a bound")
            let words = hint.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            for word in words {
                #expect(
                    !Self.intervalWords.contains { word.hasPrefix($0) },
                    "\(grade) hint \"\(hint)\" names a unit of time"
                )
            }
        }
    }

    @Test("the hints are ordered relative wording, one per grade")
    func hintsAreOrderedRelativeWording() {
        let hints = FSRSGrade.allCases.map { String(localized: $0.intervalHint) }
        #expect(hints == ["Soonest", "Sooner", "Later", "Latest"])
        #expect(Set(hints).count == FSRSGrade.allCases.count)
    }

    @Test("titles and hints are localizable resources keyed by their source text")
    func copyIsLocalizable() {
        for grade in FSRSGrade.allCases {
            #expect(grade.intervalHint.key == String(localized: grade.intervalHint))
            #expect(grade.localizedTitle.key == String(localized: grade.localizedTitle))
        }
        #expect(FSRSGrade.allCases.map { $0.localizedTitle.key } == ["Again", "Hard", "Good", "Easy"])
    }
}
