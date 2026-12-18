import Foundation

/// The server-defined push notification type, carried in the payload's `"type"` key.
///
/// **RF2 tolerant decoding:** unknown raw values decode to `.unknown(rawValue)` instead
/// of crashing. Every `switch` must explicitly handle `.unknown` — never use
/// `@unknown default` as it hides newly-added server cases from the compiler.
public enum PushNotificationType: Sendable, Equatable {
    case badgeEarned
    case tierUp
    case streakMilestone
    case insightSpark
    case readingReminder
    case streakAtRisk
    case partnerNudge
    case commitmentFollowup
    case eventReminder
    case scenarioApproved
    case scenarioRejected
    /// Local-only type for FSRS review-due notifications (not sent by the server).
    case reviewDue
    /// A push type the client does not yet recognise. Route to a safe default; never crash.
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .badgeEarned:          return "badge_earned"
        case .tierUp:               return "tier_up"
        case .streakMilestone:      return "streak_milestone"
        case .insightSpark:         return "insight_spark"
        case .readingReminder:      return "reading_reminder"
        case .streakAtRisk:         return "streak_at_risk"
        case .partnerNudge:         return "partner_nudge"
        case .commitmentFollowup:   return "commitment_followup"
        case .eventReminder:        return "event_reminder"
        case .scenarioApproved:     return "scenario_approved"
        case .scenarioRejected:     return "scenario_rejected"
        case .reviewDue:            return "review_due"
        case .unknown(let s):       return s
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "badge_earned":          self = .badgeEarned
        case "tier_up":               self = .tierUp
        case "streak_milestone":      self = .streakMilestone
        case "insight_spark":         self = .insightSpark
        case "reading_reminder":      self = .readingReminder
        case "streak_at_risk":        self = .streakAtRisk
        case "partner_nudge":         self = .partnerNudge
        case "commitment_followup":   self = .commitmentFollowup
        case "event_reminder":        self = .eventReminder
        case "scenario_approved":     self = .scenarioApproved
        case "scenario_rejected":     self = .scenarioRejected
        case "review_due":            self = .reviewDue
        default:                      self = .unknown(rawValue)
        }
    }

    /// The `UNNotificationCategory` identifier for this push type: the server's
    /// APNs `aps.category` string for the same type (OD-14), so a server push
    /// lands in a category this app registered and its actions attach.
    ///
    /// Source: `routeSpecFor` in backend `app/app/api/book/_lib/push-payload-core.ts:95-257`
    /// (deployed `ef6f6a7ee`): `badge_earned` → `ACHIEVEMENT` (`:112,122,131`),
    /// `tier_up` → `TIER_UP` (`:142`), `streak_milestone` → `STREAK` (`:153`),
    /// `insight_spark` → `INSIGHT_SPARK` (`:163`), `reading_reminder` →
    /// `READING_REMINDER` (`:173`), `streak_at_risk` → `STREAK_AT_RISK` (`:186`),
    /// `partner_nudge` → `PARTNER_NUDGE` (`:198`), `commitment_followup` →
    /// `COMMITMENT_FOLLOWUP` (`:212`), `event_reminder` → `EVENT_REMINDER` (`:224`),
    /// `scenario_approved` / `scenario_rejected` → `SCENARIO_REVIEW` (`:240`), any
    /// other type → `GENERAL` (`:252`).
    ///
    /// `review_due` is local-only (no server route pushes it), so it keeps its own
    /// identifier, ``PushCategoryIdentifier/reviewDue``, which no server category uses.
    public var categoryIdentifier: String {
        switch self {
        case .badgeEarned:          return PushCategoryIdentifier.achievement
        case .tierUp:               return PushCategoryIdentifier.tierUp
        case .streakMilestone:      return PushCategoryIdentifier.streak
        case .insightSpark:         return PushCategoryIdentifier.insightSpark
        case .readingReminder:      return PushCategoryIdentifier.readingReminder
        case .streakAtRisk:         return PushCategoryIdentifier.streakAtRisk
        case .partnerNudge:         return PushCategoryIdentifier.partnerNudge
        case .commitmentFollowup:   return PushCategoryIdentifier.commitmentFollowup
        case .eventReminder:        return PushCategoryIdentifier.eventReminder
        case .scenarioApproved, .scenarioRejected:
            return PushCategoryIdentifier.scenarioReview
        case .reviewDue:            return PushCategoryIdentifier.reviewDue
        // RF2: a type this build does not know lands where the server puts it.
        case .unknown:              return PushCategoryIdentifier.general
        }
    }

    /// All known (non-unknown) push types. Registration reads ``PushCategoryTable``.
    public static let known: [PushNotificationType] = [
        .badgeEarned, .tierUp, .streakMilestone, .insightSpark,
        .readingReminder, .streakAtRisk, .partnerNudge, .commitmentFollowup,
        .eventReminder, .scenarioApproved, .scenarioRejected, .reviewDue
    ]
}

// MARK: - Notification action identifiers

/// The `UNNotificationAction` identifiers this app registers or still honours.
/// What each one does is ``PushCategoryTable`` (registered actions) and
/// ``PushResponseRouting`` (every identifier a response can carry).
public enum PushActionIdentifier {
    /// Foreground action: opens the notification's own destination, exactly as
    /// a tap on the notification does (the server's `route`, else the per-type
    /// table in ``PushNotificationHandler``).
    public static let open          = "CF_ACTION_OPEN"
    /// Foreground action: opens the Reviews tab immediately.
    public static let reviewNow     = "CF_ACTION_REVIEW_NOW"
    /// Background action: re-delivers the notification later
    /// (``NotificationSnoozePolicy``); it opens nothing.
    public static let snooze        = "CF_ACTION_SNOOZE"
    /// Legacy foreground action of the pre-OD-14 `CF_*` categories. No registered
    /// category carries it any more; a response that still names it (a
    /// notification delivered before this build) keeps routing to its chapter.
    public static let openChapter   = "CF_ACTION_OPEN_CHAPTER"
}
