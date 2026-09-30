import Foundation
@testable import EngagementFeature
import Networking

// MARK: - Deployed-shape bodies (W0-ENGAGE02)
//
// Copied from the DEPLOYED route source (backend ef6f6a7ee), not from the
// canonical `{dashboard:{…}}` shape no deployed server sends.

enum DeployedEngagementBody {

    /// `GET /book/me/dashboard` — `me/dashboard/route.ts:131-148`: the web
    /// aggregate, no `dashboard` key. `readingDays` rows per
    /// `_lib/book-metrics-repo.ts:133-159` (`dayKey` is UTC `yyyy-MM-dd`,
    /// `me/reading-sessions/route.ts:28-35,59`); forced to `[]` when history is
    /// opted out (`route.ts:124-140`) or the optional read failed, which
    /// `warnings` names (`route.ts:119`, `dashboard-partial.ts:27-34,60-73`).
    /// `bookStates`/`chapterStates` are arrays (`_lib/book-state-repo.ts:95,174`).
    static func dashboard(
        readingDays: [String: Int] = [:],
        saveReadingHistory: Bool = true,
        warnings: [String] = []
    ) -> Data {
        let rows = readingDays.keys.sorted().map { key in
            #"{"userId":"u-1","dayKey":"\#(key)","totalActiveMs":\#(readingDays[key] ?? 0),"#
                + #""updatedAt":"\#(key)T14:02:00.000Z","lastActivityAt":"\#(key)T14:02:00.000Z"}"#
        }
        let sent = saveReadingHistory && !warnings.contains("readingDays")
        let warningList = warnings.map { "\"\($0)\"" }.joined(separator: ",")
        let body = #"""
        {"catalog":[],"entitlement":{"plan":"FREE"},"profile":null,
         "settings":{"privacy":{"saveReadingHistory":\#(saveReadingHistory)}},
         "progress":[],"bookStates":[],"chapterStates":[],"saved":[],
         "readingDays":[\#(sent ? rows.joined(separator: ",") : "")],
         "badgeAwards":[],"insightPointsBalance":140,
         "partial":\#(!warnings.isEmpty),"warnings":[\#(warningList)]}
        """#
        return Data(body.utf8)
    }

    /// `GET /book/me/streak` — `me/streak/route.ts:29-43`.
    static let streak = Data(#"""
    {"currentStreak":3,"longestStreak":7,"lastActiveDate":"2026-09-25","shieldsHeld":1,
     "consistencyScore":40,"nextMilestone":{"days":7,"ip":50,"daysRemaining":4},"milestonesReached":[3]}
    """#.utf8)

    /// `GET /book/me/reviews?mode=stats` — `me/reviews/route.ts:27-31` +
    /// `_lib/fsrs-repo.ts:290-317`. `dueCards` is the TOTAL.
    static func reviewStats(dueCards: Int) -> Data {
        Data(#"{"stats":{"totalCards":12,"dueCards":\#(dueCards),"avgRetrievability":0.873,"bookIds":["book-a"]}}"#.utf8)
    }

    /// `GET /book/me/reviews` (due mode) — `me/reviews/route.ts:68-95`: `count`
    /// is the length of THIS page, not the total.
    static let dueReviewPage = Data(#"{"cards":[],"count":20,"items":[],"nextCursor":"c-1","hasMore":true}"#.utf8)

    /// `GET /book/me/progress` with no rows.
    static let emptyProgress = Data(#"{"progress":[]}"#.utf8)
}

extension Endpoint {
    /// Whether this is the `mode=stats` review request.
    var isReviewStats: Bool {
        path == "/book/me/reviews" && query.contains { $0.name == "mode" && $0.value == "stats" }
    }
}

extension ReadingDayClock {
    /// A fixed instant, read in an explicit device zone — never the host's.
    static func fixed(_ iso: String, zone: String) -> ReadingDayClock {
        let instant = ISO8601DateFormatter().date(from: iso) ?? Date(timeIntervalSince1970: 0)
        let tz = TimeZone(identifier: zone) ?? .gmt
        return ReadingDayClock(now: { instant }, deviceTimeZone: { tz })
    }
}
