import Foundation
import CoreKit

// MARK: - PushNotificationHandler (platform-independent routing logic)

/// Parses an incoming push notification userInfo payload and produces the
/// `chapterflow://` deep-link URL the app should navigate to.
///
/// **Payload contract (per docs/ios/PUSH-CONTRACT.md §2, §4):** the server puts
/// the destination in the top-level `"route"` key
/// (`_lib/push-payload-core.ts` `buildApnsPayload`). Routing prefers, in order:
/// 1. `"route"`, when it parses to a known ``DeepLink`` destination (CL-057);
/// 2. a legacy `"deepLink"` key with a `chapterflow://` URL, used verbatim;
/// 3. the per-type table below, from `"type"`, `"bookId"` and `"chapterNumber"`.
///
/// The inline action buttons (Review now, Open chapter) keep their behaviour:
/// they name their own destination, so a tap on one is not overridden by the
/// payload's `route` (it never was by anything but an explicit `deepLink`).
///
/// **RF2:** an unrecognised `"type"` falls through to the notification inbox,
/// the server's documented fallback, and never crashes. No row of the table
/// emits `chapterflow://engagement`, which names no screen.
///
/// **Per-type table (used only when the payload carries no usable route):**
/// | type                 | default deep-link                                  |
/// |----------------------|----------------------------------------------------|
/// | badge_earned         | chapterflow://progress/achievements                |
/// | tier_up              | chapterflow://progress/tier                        |
/// | streak_milestone     | chapterflow://progress/streak                      |
/// | insight_spark        | chapterflow://book/{id}/chapter/{n} or progress    |
/// | reading_reminder     | chapterflow://book/{id}/chapter/{n} or library     |
/// | streak_at_risk       | chapterflow://review                               |
/// | partner_nudge        | chapterflow://profile                              |
/// | commitment_followup  | chapterflow://book/{id}/chapter/{n} or library     |
/// | event_reminder       | chapterflow://events                               |
/// | scenario_approved    | chapterflow://scenarios                            |
/// | scenario_rejected    | chapterflow://scenarios                            |
/// | unknown              | chapterflow://notifications                        |
public enum PushNotificationHandler {

    // MARK: - Public API

    /// Extracts the routing URL from raw `userInfo` and an action identifier.
    ///
    /// This overload is platform-independent and can be called from unit tests
    /// on macOS as well as from the UIKit `UNUserNotificationCenterDelegate`.
    ///
    /// Never returns `nil` — every push type maps to a destination, the
    /// notification inbox at worst.
    public static func routingURL(
        userInfo: [AnyHashable: Any],
        actionIdentifier: String
    ) -> URL {
        // 0. Payload fields.
        let typeRaw = userInfo["type"] as? String ?? ""
        let pushType = PushNotificationType(rawValue: typeRaw)
        let bookId = userInfo["bookId"] as? String
        let chapterNumber = userInfo["chapterNumber"] as? Int
            ?? (userInfo["chapterNumber"] as? String).flatMap(Int.init)
        let actionURL = urlForAction(actionIdentifier, bookId: bookId, chapter: chapterNumber)

        // 1. The server's route, when it names a screen this app knows — unless
        //    an inline action button named its own destination.
        if actionURL == nil, let route = serverRoute(userInfo["route"]) {
            return route
        }

        // 2. An explicit legacy deep link embedded in the payload.
        if let urlString = userInfo["deepLink"] as? String,
           let url = URL(string: urlString),
           url.scheme?.lowercased() == "chapterflow" {
            return url
        }

        // 3. Action-button overrides (inline notification actions).
        if let actionURL {
            return actionURL
        }

        // 4. Default per-type routing (RF2: unknown → the inbox, never crashes).
        return urlForType(pushType, bookId: bookId, chapter: chapterNumber)
    }

    /// The per-type destination for a push or inbox row that carries no usable
    /// route of its own. Never `chapterflow://engagement`.
    public static func defaultURL(forTypeRaw typeRaw: String) -> URL {
        urlForType(PushNotificationType(rawValue: typeRaw), bookId: nil, chapter: nil)
    }

    // MARK: - Private helpers

    /// `value` as a `chapterflow://` URL that parses to a known destination,
    /// or `nil` (absent, not a string, another scheme, or `.unknown`).
    private static func serverRoute(_ value: Any?) -> URL? {
        guard let raw = value as? String, let url = URL(string: raw),
              url.scheme?.lowercased() == DeepLink.scheme,
              let link = DeepLink(url: url) else { return nil }
        if case .unknown = link { return nil }
        return url
    }

    private static func urlForAction(_ action: String, bookId: String?, chapter: Int?) -> URL? {
        switch action {
        case PushActionIdentifier.reviewNow:
            return deepLinkURL("review")
        case PushActionIdentifier.openChapter:
            return chapterOrFallback(bookId: bookId, chapter: chapter, fallback: "library")
        default:
            return nil
        }
    }

    private static func urlForType(_ type: PushNotificationType, bookId: String?, chapter: Int?) -> URL {
        switch type {
        case .badgeEarned:
            return deepLinkURL("progress/achievements")
        case .tierUp:
            return deepLinkURL("progress/tier")
        case .streakMilestone:
            return deepLinkURL("progress/streak")
        case .eventReminder:
            return deepLinkURL("events")
        case .scenarioApproved, .scenarioRejected:
            return deepLinkURL("scenarios")
        case .unknown:
            return deepLinkURL("notifications")
        case .insightSpark:
            return chapterOrFallback(bookId: bookId, chapter: chapter, fallback: "progress")
        case .readingReminder, .commitmentFollowup:
            return chapterOrFallback(bookId: bookId, chapter: chapter, fallback: "library")
        case .streakAtRisk, .reviewDue:
            return deepLinkURL("review")
        case .partnerNudge:
            return deepLinkURL("profile")
        }
    }

    private static func chapterOrFallback(bookId: String?, chapter: Int?, fallback: String) -> URL {
        if let bid = bookId, let num = chapter {
            return deepLinkURL("book/\(bid)/chapter/\(num)")
        }
        return deepLinkURL(fallback)
    }

    private static func deepLinkURL(_ path: String) -> URL {
        // Force-unwrap is safe: we own the scheme and only pass valid path strings.
        URL(string: "chapterflow://\(path)")!
    }
}

// MARK: - UIKit-only extensions

#if canImport(UIKit)
@preconcurrency import UserNotifications

public extension PushNotificationHandler {
    /// Extracts the routing URL from a `UNNotificationResponse` (a tap or action press).
    static func routingURL(for response: UNNotificationResponse) -> URL {
        routingURL(
            userInfo: response.notification.request.content.userInfo,
            actionIdentifier: response.actionIdentifier
        )
    }
}

// MARK: - Push routing bridge

/// A thread-safe bridge between UIKit app-delegate notification callbacks and
/// the `@Observable` `AppModel` that owns navigation.
///
/// **Wiring (P9.7):**
/// 1. Set `notificationCoordinator` at app startup (before any notification fires).
/// 2. Assign `onNotificationTapped` from `AppModel` / `AppRootView`.
/// 3. Assign `onNotificationSnoozed` to handle snooze rescheduling (call
///    `LocalNotificationScheduler.shared.snoozeRequest(identifier:content:until:)`).
/// 4. Call `willPresentNotification(_:)` from `willPresent` delegate method to
///    track foreground push-received analytics.
public final class PushRoutingBridge: @unchecked Sendable {
    public static let shared = PushRoutingBridge()

    // MARK: - Callbacks

    /// Called on the main actor when the user taps a notification or an inline action
    /// (excluding snooze). Set from `AppModel` / `AppRootView`.
    @MainActor
    public var onNotificationTapped: ((URL) -> Void)?

    /// Called on the main actor when the user triggers the Snooze inline action.
    /// The handler should call `LocalNotificationScheduler.shared.snoozeRequest(…)`.
    @MainActor
    public var onNotificationSnoozed: ((UNNotificationResponse) -> Void)?

    // MARK: - Coordinator (for analytics)

    /// Set at app startup to enable open/received analytics attribution.
    @MainActor
    public var notificationCoordinator: NotificationCoordinator?

    private init() {}

    // MARK: - Delegate call-throughs

    /// Call from `AppDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:)`.
    ///
    /// Attributes the open or snooze action to analytics, then routes:
    /// - Snooze action → `onNotificationSnoozed`
    /// - All other actions / taps → `onNotificationTapped`
    public nonisolated func didReceiveResponse(_ response: UNNotificationResponse) {
        let url = PushNotificationHandler.routingURL(for: response)
        let userInfo = response.notification.request.content.userInfo
        let typeRaw  = userInfo["type"] as? String ?? ""
        let pushType = PushNotificationType(rawValue: typeRaw)
        let action   = response.actionIdentifier

        Task { @MainActor [self] in
            // Analytics: attribute the open (or snooze action) by type
            if let coord = notificationCoordinator {
                await coord.didOpenNotification(type: pushType, action: action, url: url)
            }

            if action == PushActionIdentifier.snooze {
                onNotificationSnoozed?(response)
            } else {
                onNotificationTapped?(url)
            }
        }
    }

    /// Call from `AppDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:)`.
    ///
    /// Tracks the foreground push-received event and marks the type in the dedup ledger
    /// so a concurrent local reminder for the same topic is suppressed.
    public nonisolated func willPresentNotification(_ notification: UNNotification) {
        let userInfo = notification.request.content.userInfo
        let typeRaw  = userInfo["type"] as? String ?? ""
        let pushType = PushNotificationType(rawValue: typeRaw)
        let targetId = userInfo["targetId"] as? String

        Task { @MainActor [self] in
            if let coord = notificationCoordinator {
                await coord.didReceivePush(type: pushType, targetId: targetId)
            }
        }
    }
}
#endif
