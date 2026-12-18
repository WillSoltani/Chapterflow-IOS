import Foundation

/// A typed analytics event covering the app's key funnels.
///
/// Each case maps to a stable snake_case `name`, plus a set of string
/// `properties`; ``AnalyticsWireMapping`` turns both into the one request the
/// deployed beacon route accepts. Keeping this an enum (rather than free-form strings)
/// means the funnel is defined in one place and is impossible to typo at a call
/// site. Use `.custom` sparingly for one-off events not worth a dedicated case.
public enum AnalyticsEvent: Sendable, Equatable {
    case appOpen
    case signIn(method: String)
    case signOut
    case onboardingStep(index: Int)
    case bookStarted(bookId: String)
    case chapterOpened(bookId: String, chapter: Int)
    case chapterCompleted(bookId: String, chapter: Int)
    case quizStarted(bookId: String, chapter: Int)
    case quizSubmitted(bookId: String, chapter: Int, score: Int)
    case paywallViewed(source: String)
    case purchase(productId: String)
    case referralShared
    case notificationPrimingShown
    case notificationPrimingAccepted
    case notificationPrimingDismissed
    case notificationOSGranted
    case notificationOSDenied
    case notificationProvisionalGranted
    /// A local notification was successfully scheduled (i.e. added to UNUserNotificationCenter).
    case notificationSent(type: String)
    /// A server push notification was received by the device (foreground or background).
    case notificationReceived(type: String)
    /// The user tapped a notification or triggered an inline action on one.
    case notificationOpened(type: String, action: String)
    /// A spaced-repetition review session completed.
    case reviewCompleted(reviewed: Int)
    /// The user shared a card (streak, badge, chapter, or book) via the share sheet.
    case share(cardType: String)
    case custom(name: String, properties: [String: String])

    /// The stable wire name for this event.
    public var name: String {
        switch self {
        case .appOpen: return "app_open"
        case .signIn: return "sign_in"
        case .signOut: return "sign_out"
        case .onboardingStep: return "onboarding_step"
        case .bookStarted: return "book_started"
        case .chapterOpened: return "chapter_opened"
        case .chapterCompleted: return "chapter_completed"
        case .quizStarted: return "quiz_started"
        case .quizSubmitted: return "quiz_submitted"
        case .paywallViewed: return "paywall_viewed"
        case .purchase: return "purchase"
        case .referralShared: return "referral_shared"
        case .notificationPrimingShown: return "notification_priming_shown"
        case .notificationPrimingAccepted: return "notification_priming_accepted"
        case .notificationPrimingDismissed: return "notification_priming_dismissed"
        case .notificationOSGranted: return "notification_os_granted"
        case .notificationOSDenied: return "notification_os_denied"
        case .notificationProvisionalGranted: return "notification_provisional_granted"
        case .notificationSent:              return "notification_sent"
        case .notificationReceived:          return "notification_received"
        case .notificationOpened:            return "notification_opened"
        case .reviewCompleted:               return "review_completed"
        case .share:                         return "share"
        case .custom(let name, _): return name
        }
    }

    /// Every funnel case as a representative value — the walkable facade surface
    /// used by the privacy-inventory reconciliation test (CF-054). `.custom` is
    /// excluded because its name is caller-supplied; known custom emitters are
    /// enumerated separately in ``AnalyticsCollectionSurface``.
    ///
    /// A new case added to this enum must be added here (and to the committed
    /// inventory) or the reconciliation test fails.
    public static let funnelSurface: [AnalyticsEvent] = [
        .appOpen,
        .signIn(method: ""),
        .signOut,
        .onboardingStep(index: 0),
        .bookStarted(bookId: ""),
        .chapterOpened(bookId: "", chapter: 0),
        .chapterCompleted(bookId: "", chapter: 0),
        .quizStarted(bookId: "", chapter: 0),
        .quizSubmitted(bookId: "", chapter: 0, score: 0),
        .paywallViewed(source: ""),
        .purchase(productId: ""),
        .referralShared,
        .notificationPrimingShown,
        .notificationPrimingAccepted,
        .notificationPrimingDismissed,
        .notificationOSGranted,
        .notificationOSDenied,
        .notificationProvisionalGranted,
        .notificationSent(type: ""),
        .notificationReceived(type: ""),
        .notificationOpened(type: "", action: ""),
        .reviewCompleted(reviewed: 0),
        .share(cardType: "")
    ]

    /// The event's properties, as a flat string dictionary suitable for JSON.
    public var properties: [String: String] {
        switch self {
        case .appOpen, .signOut, .referralShared,
             .notificationPrimingShown, .notificationPrimingAccepted, .notificationPrimingDismissed,
             .notificationOSGranted, .notificationOSDenied, .notificationProvisionalGranted:
            return [:]
        case .signIn(let method):
            return ["method": method]
        case .onboardingStep(let index):
            return ["index": String(index)]
        case .bookStarted(let bookId):
            return ["bookId": bookId]
        case .chapterOpened(let bookId, let chapter),
             .chapterCompleted(let bookId, let chapter),
             .quizStarted(let bookId, let chapter):
            return ["bookId": bookId, "chapter": String(chapter)]
        case .quizSubmitted(let bookId, let chapter, let score):
            return ["bookId": bookId, "chapter": String(chapter), "score": String(score)]
        case .paywallViewed(let source):
            return ["source": source]
        case .purchase(let productId):
            return ["productId": productId]
        // `notificationType`, not `type`: `type` is the beacon route's own
        // category key (`beacon/route.ts:109`), so a property of that name
        // would overwrite it (CL-067).
        case .notificationSent(let type):
            return ["notificationType": type]
        case .notificationReceived(let type):
            return ["notificationType": type]
        case .notificationOpened(let type, let action):
            return ["notificationType": type, "action": action]
        case .reviewCompleted(let reviewed):
            return ["reviewed": String(reviewed)]
        case .share(let cardType):
            return ["cardType": cardType]
        case .custom(_, let properties):
            return properties
        }
    }
}
