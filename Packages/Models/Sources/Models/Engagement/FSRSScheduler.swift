import Foundation

// MARK: - FSRSGrade

/// The four review grades a user can assign to a card.
///
/// Maps 1:1 to the server's `FSRSRating` (1=Again, 2=Hard, 3=Good, 4=Easy).
///
/// The server alone schedules a graded card (`POST /book/me/reviews/{cardId}`
/// returns the new schedule). The app computes no interval, so the copy below
/// says only how the grades compare to each other — never a number of days.
public enum FSRSGrade: Int, Sendable, CaseIterable, Identifiable {
    case again = 1
    case hard  = 2
    case good  = 3
    case easy  = 4

    public var id: Int { rawValue }

    public var localizedTitle: LocalizedStringResource {
        switch self {
        case .again: return LocalizedStringResource("Again", comment: "Review grade: the reader did not recall the card.")
        case .hard:  return LocalizedStringResource("Hard", comment: "Review grade: recalled with difficulty.")
        case .good:  return LocalizedStringResource("Good", comment: "Review grade: recalled.")
        case .easy:  return LocalizedStringResource("Easy", comment: "Review grade: recalled without effort.")
        }
    }

    /// A short hint shown below each grade button: when the card comes back,
    /// relative to the other grades. Never an interval — the server picks it.
    public var intervalHint: LocalizedStringResource {
        switch self {
        case .again: return LocalizedStringResource("Soonest", comment: "Review grade hint: this grade brings the card back soonest of the four. Never a number of days.")
        case .hard:  return LocalizedStringResource("Sooner", comment: "Review grade hint: this grade brings the card back sooner than Good. Never a number of days.")
        case .good:  return LocalizedStringResource("Later", comment: "Review grade hint: this grade brings the card back later than Hard. Never a number of days.")
        case .easy:  return LocalizedStringResource("Latest", comment: "Review grade hint: this grade brings the card back latest of the four. Never a number of days.")
        }
    }
}
