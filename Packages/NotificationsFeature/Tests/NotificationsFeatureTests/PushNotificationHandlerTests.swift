import Testing
import Foundation
import CoreKit
import Models
@testable import NotificationsFeature

// MARK: - PushNotificationHandler routing tests

@Suite("PushNotificationHandler")
struct PushNotificationHandlerTests {

    // MARK: - Explicit deepLink in payload

    @Test("explicit deepLink in payload is used verbatim")
    func explicitDeepLink() {
        let url = handler(
            userInfo: ["deepLink": "chapterflow://review", "type": "streak_at_risk"],
            action: "com.apple.UNNotificationDefaultActionIdentifier"
        )
        #expect(url.absoluteString == "chapterflow://review")
    }

    @Test("non-chapterflow deepLink in payload is ignored; falls back to type routing")
    func invalidDeepLinkFallsBack() {
        let url = handler(
            userInfo: ["deepLink": "https://example.com", "type": "streak_at_risk"],
            action: "com.apple.UNNotificationDefaultActionIdentifier"
        )
        // streak_at_risk default → review
        #expect(url.absoluteString == "chapterflow://review")
    }

    // MARK: - Per-type routing (default action / tap)

    let defaultAction = "com.apple.UNNotificationDefaultActionIdentifier"

    // CL-057: these rows pinned `chapterflow://engagement`, a destination that
    // names no screen (the router dropped it on Home). They are re-pinned
    // DELIBERATELY to the screens the server's own routes name.
    @Test("badge_earned without a route opens achievements")
    func badgeEarned() {
        let url = handler(userInfo: ["type": "badge_earned"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://progress/achievements")
    }

    @Test("tier_up without a route opens tier")
    func tierUp() {
        let url = handler(userInfo: ["type": "tier_up"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://progress/tier")
    }

    @Test("streak_milestone without a route opens streak")
    func streakMilestone() {
        let url = handler(userInfo: ["type": "streak_milestone"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://progress/streak")
    }

    @Test("streak_at_risk routes to review")
    func streakAtRisk() {
        let url = handler(userInfo: ["type": "streak_at_risk"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://review")
    }

    @Test("partner_nudge routes to profile")
    func partnerNudge() {
        let url = handler(userInfo: ["type": "partner_nudge"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://profile")
    }

    @Test("event_reminder without a route opens the events hub")
    func eventReminder() {
        let url = handler(userInfo: ["type": "event_reminder"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://events")
    }

    @Test("scenario_approved without a route opens the scenarios hub")
    func scenarioApproved() {
        let url = handler(userInfo: ["type": "scenario_approved"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://scenarios")
    }

    @Test("scenario_rejected without a route opens the scenarios hub")
    func scenarioRejected() {
        let url = handler(userInfo: ["type": "scenario_rejected"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://scenarios")
    }

    // MARK: - insight_spark / reading_reminder / commitment_followup with chapter payload

    @Test("insight_spark with bookId+chapterNumber routes to chapter")
    func insightSparkWithChapter() {
        let url = handler(
            userInfo: ["type": "insight_spark", "bookId": "b-123", "chapterNumber": 4],
            action: defaultAction
        )
        #expect(url.absoluteString == "chapterflow://book/b-123/chapter/4")
    }

    @Test("insight_spark without chapter info opens progress")
    func insightSparkNoChapter() {
        let url = handler(userInfo: ["type": "insight_spark"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://progress")
    }

    @Test("reading_reminder with chapter routes to chapter")
    func readingReminderWithChapter() {
        let url = handler(
            userInfo: ["type": "reading_reminder", "bookId": "b-abc", "chapterNumber": 2],
            action: defaultAction
        )
        #expect(url.absoluteString == "chapterflow://book/b-abc/chapter/2")
    }

    @Test("reading_reminder without chapter routes to library")
    func readingReminderNoChapter() {
        let url = handler(userInfo: ["type": "reading_reminder"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://library")
    }

    @Test("commitment_followup with chapter routes to chapter")
    func commitmentFollowupWithChapter() {
        let url = handler(
            userInfo: ["type": "commitment_followup", "bookId": "b-xyz", "chapterNumber": 7],
            action: defaultAction
        )
        #expect(url.absoluteString == "chapterflow://book/b-xyz/chapter/7")
    }

    @Test("commitment_followup without chapter routes to library")
    func commitmentFollowupNoChapter() {
        let url = handler(userInfo: ["type": "commitment_followup"], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://library")
    }

    // MARK: - Inline action overrides

    @Test("OPEN_CHAPTER action with bookId+chapterNumber routes to chapter")
    func openChapterActionWithPayload() {
        let url = handler(
            userInfo: ["type": "reading_reminder", "bookId": "b-1", "chapterNumber": 3],
            action: "CF_ACTION_OPEN_CHAPTER"
        )
        #expect(url.absoluteString == "chapterflow://book/b-1/chapter/3")
    }

    @Test("OPEN_CHAPTER action without chapter info routes to library")
    func openChapterActionNoPayload() {
        let url = handler(
            userInfo: ["type": "reading_reminder"],
            action: "CF_ACTION_OPEN_CHAPTER"
        )
        #expect(url.absoluteString == "chapterflow://library")
    }

    @Test("REVIEW_NOW action routes to review regardless of type")
    func reviewNowAction() {
        let url = handler(
            userInfo: ["type": "streak_at_risk"],
            action: "CF_ACTION_REVIEW_NOW"
        )
        #expect(url.absoluteString == "chapterflow://review")
    }

    // MARK: - RF2: unknown type is handled safely

    @Test("RF2: completely unknown type opens the inbox (the server's fallback) — never crashes")
    func unknownTypeSafeDefault() {
        let url = handler(
            userInfo: ["type": "a_brand_new_server_type_2026"],
            action: defaultAction
        )
        #expect(url.absoluteString == "chapterflow://notifications")
    }

    @Test("RF2: missing type key opens the inbox")
    func missingTypeSafeDefault() {
        let url = handler(userInfo: [:], action: defaultAction)
        #expect(url.absoluteString == "chapterflow://notifications")
    }

    // MARK: - chapterNumber as String (some push providers stringify numbers)

    @Test("chapterNumber as string is parsed correctly")
    func chapterNumberAsString() {
        let url = handler(
            userInfo: ["type": "reading_reminder", "bookId": "b-1", "chapterNumber": "5"],
            action: defaultAction
        )
        #expect(url.absoluteString == "chapterflow://book/b-1/chapter/5")
    }

    // MARK: - CL-057: the server's `route` key

    /// RED PROOF (base fcb766b, red/CL-057.txt): `routingURL` read only
    /// `userInfo["deepLink"]`, never `route`, so a deployed tier-up push
    /// (`_lib/push-payload-core.ts` `buildApnsPayload` :322-339) fell through to
    /// the type table and `chapterflow://engagement`.
    @Test("push routing prefers the server's top-level route key")
    func pushRoutingPrefersServerRouteKey() {
        // The deployed APNs payload shape (PUSH-CONTRACT.md §2).
        let tierUp: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Tier up", "body": "You reached Analyst"], "category": "TIER_UP"],
            "type": "tier_up", "route": "chapterflow://progress/tier", "data": ["tier": "analyst"],
        ]
        #expect(handler(userInfo: tierUp, action: defaultAction).absoluteString == "chapterflow://progress/tier")

        // Route beats a legacy deepLink and the type table.
        let journeyDone: [AnyHashable: Any] = [
            "type": "badge_earned", "route": "chapterflow://journeys/j-habits",
            "deepLink": "chapterflow://library",
        ]
        #expect(handler(userInfo: journeyDone, action: defaultAction).absoluteString == "chapterflow://journeys/j-habits")

        // A route this app cannot place (or a foreign scheme) is skipped: the
        // next source decides, never a dead link.
        let unknownRoute: [AnyHashable: Any] = ["type": "tier_up", "route": "chapterflow://somewhere/new"]
        #expect(handler(userInfo: unknownRoute, action: defaultAction).absoluteString == "chapterflow://progress/tier")
        let foreign: [AnyHashable: Any] = ["type": "streak_milestone", "route": "https://example.com/x"]
        #expect(handler(userInfo: foreign, action: defaultAction).absoluteString == "chapterflow://progress/streak")
        let withDeepLink: [AnyHashable: Any] = ["route": 42, "deepLink": "chapterflow://review"]
        #expect(handler(userInfo: withDeepLink, action: defaultAction).absoluteString == "chapterflow://review")
    }

    @Test("an inline action button keeps its own destination over the payload's route")
    func actionButtonsKeepTheirDestinationOverRoute() {
        let atRisk: [AnyHashable: Any] = ["type": "streak_at_risk", "route": "chapterflow://progress/streak"]
        #expect(handler(userInfo: atRisk, action: "CF_ACTION_REVIEW_NOW").absoluteString == "chapterflow://review")
        let reminder: [AnyHashable: Any] = [
            "type": "reading_reminder", "route": "chapterflow://home", "bookId": "b-1", "chapterNumber": 3,
        ]
        #expect(handler(userInfo: reminder, action: "CF_ACTION_OPEN_CHAPTER").absoluteString == "chapterflow://book/b-1/chapter/3")
        #expect(handler(userInfo: reminder, action: defaultAction).absoluteString == "chapterflow://home")
    }

    /// Every type the server or the app sends, plus an unknown one and no type
    /// at all: none of them is routed to `chapterflow://engagement`, the push
    /// table and the inbox fallback alike.
    @Test("no type, and no inbox fallback, emits chapterflow://engagement")
    func noTypeOrInboxFallbackEmitsEngagement() {
        let types = [
            "badge_earned", "tier_up", "streak_milestone", "insight_spark", "reading_reminder",
            "streak_at_risk", "partner_nudge", "commitment_followup", "event_reminder",
            "scenario_approved", "scenario_rejected", "review_due", "a_brand_new_server_type_2026", "",
        ]
        for type in types {
            let pushed = handler(userInfo: ["type": type], action: defaultAction)
            #expect(pushed.host != "engagement", "push type '\(type)' -> \(pushed)")
            #expect(DeepLink(url: pushed).map { if case .unknown = $0 { false } else { true } } == true,
                    "push type '\(type)' -> \(pushed) names no destination")

            let row = AppNotification(
                notificationId: "n-\(type)", type: NotificationKind(rawValue: type), title: "T", body: "B",
                isRead: false, createdAt: "2026-09-26T12:00:00Z", deepLink: nil
            )
            let tapped = NotificationInboxModel.routingURL(for: row)
            #expect(tapped != nil && tapped?.host != "engagement", "inbox row '\(type)' -> \(String(describing: tapped))")
        }
        for kind in [NotificationKind.quizUnlocked, .streakReminder, .badgeEarned, .reviewDue] {
            let row = AppNotification(
                notificationId: "n", type: kind, title: "T", body: "B",
                isRead: false, createdAt: "2026-09-26T12:00:00Z", deepLink: nil
            )
            #expect(NotificationInboxModel.routingURL(for: row)?.host != "engagement", "\(kind)")
        }
    }

    // MARK: - Helper

    private func handler(userInfo: [AnyHashable: Any], action: String) -> URL {
        PushNotificationHandler.routingURL(userInfo: userInfo, actionIdentifier: action)
    }
}
