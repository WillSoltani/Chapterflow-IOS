#if DEBUG
import CoreGraphics
import Foundation
import ImageIO

// swiftlint:disable line_length
/// Route table for ``CFStubURLProtocol``.
/// Maps URL path prefixes → (statusCode, JSON body) used by XCUITests.
nonisolated enum CFStubRoutes {

    struct Response: Sendable {
        enum CachePolicy: Sendable {
            case allowed
            case notAllowed
        }

        let statusCode: Int
        let body: Data
        let contentType: String
        let cachePolicy: CachePolicy
    }

    // MARK: - Lookup

    /// - Parameter query: the request's query string. The table itself matches
    ///   path prefixes only; the query is read solely by the routes that the
    ///   deployed server answers differently per query (``queryRoute(for:method:query:)``).
    nonisolated static func response(for path: String, method: String, query: String? = nil) -> Response? {
        if let refusal = reviewGradeRefusal(for: path, method: method) {
            return refusal
        }
        if let failure = profileFailure(for: path, method: method) {
            return failure
        }
        if let answer = queryRoute(for: path, method: method, query: query) {
            return answer
        }

        if path.hasPrefix(artworkPathPrefix), path.hasSuffix(".png"), method == "GET" {
            return Response(
                statusCode: 200,
                body: artworkPNG,
                contentType: "image/png",
                cachePolicy: .allowed
            )
        }

        // Longest-prefix wins: a specific route like `/book/books/{id}` must beat
        // the shorter `/book/books` (catalog) prefix, regardless of table order.
        var best: (route: Route, handler: () -> String)?
        for (route, handler) in routes
        where path.hasPrefix(route.path) && (route.method == nil || route.method == method) {
            if best == nil || route.path.count > best!.route.path.count {
                best = (route, handler)
            }
        }
        guard let handler = best?.handler else { return nil }
        return Response(
            statusCode: 200,
            body: handler().data(using: .utf8) ?? Data(),
            contentType: "application/json",
            cachePolicy: .notAllowed
        )
    }

    static let artworkPathPrefix = "/covers/atomic-habits-"

    /// `CF_STUB_REVIEW_GRADE_REFUSED=1` makes every review-grade POST answer 503.
    ///
    /// A grade is durable before it is sent, so "the session advanced" cannot
    /// tell a reader whether the server took it. This flag is what a journey
    /// uses to prove the app reports the difference rather than assuming it: the
    /// grade stays in the outbox and the app must say so. Off by default, so no
    /// other test's server changes.
    private nonisolated static func reviewGradeRefusal(
        for path: String,
        method: String
    ) -> Response? {
        guard ProcessInfo.processInfo.environment["CF_STUB_REVIEW_GRADE_REFUSED"] == "1",
              method == "POST",
              path.hasPrefix("/book/me/reviews/") else { return nil }
        let body = #"{"error":{"code":"service_unavailable","message":"Stub: grade refused"}}"#
        return Response(
            statusCode: 503,
            body: body.data(using: .utf8) ?? Data(),
            contentType: "application/json",
            cachePolicy: .notAllowed
        )
    }

    /// `CF_STUB_PROFILE_FAILS=1` makes the social profile read answer 503.
    ///
    /// Streak and Today's Goal are reached from the Profile tab, but they are
    /// the reader's own engagement screens, not the social profile's. This is
    /// the launch that proves they stay reachable when the profile cannot load
    /// (CR1-ungated-branch-review-07). Off by default.
    private nonisolated static func profileFailure(for path: String, method: String) -> Response? {
        guard ProcessInfo.processInfo.environment["CF_STUB_PROFILE_FAILS"] == "1",
              method == "GET",
              path == "/book/me/profile" || path == "/book/me/badges" else { return nil }
        let body = #"{"error":{"code":"service_unavailable","message":"Stub: profile unavailable"}}"#
        return Response(
            statusCode: 503,
            body: body.data(using: .utf8) ?? Data(),
            contentType: "application/json",
            cachePolicy: .notAllowed
        )
    }

    /// Routes whose deployed answer depends on the query, which the prefix
    /// table cannot see.
    ///
    /// `GET /book/me/reviews?mode=stats` is the due-review TOTAL; without this
    /// it would receive the due deck, which has no `stats` key at all.
    private nonisolated static func queryRoute(for path: String, method: String, query: String?) -> Response? {
        guard method == "GET", path == "/book/me/reviews",
              let query,
              let items = URLComponents(string: "?" + query)?.queryItems,
              items.contains(where: { $0.name == "mode" && $0.value == "stats" }) else { return nil }
        return Response(
            statusCode: 200,
            body: reviewStats.data(using: .utf8) ?? Data(),
            contentType: "application/json",
            cachePolicy: .notAllowed
        )
    }

    // MARK: - Route table

    private struct Route: Hashable {
        let path: String
        let method: String?
    }

    private static let routes: [(Route, @Sendable () -> String)] = [

        // ── Auth / identity ────────────────────────────────────────────────────
        (Route(path: "/auth/session", method: nil), { session }),
        (Route(path: "/me", method: nil), { me }),

        // ── Catalog ───────────────────────────────────────────────────────────
        (Route(path: "/book/books", method: "GET"), { catalog }),

        // ── Book detail / state ───────────────────────────────────────────────
        (Route(path: "/book/me/books/b-atomic-habits/start", method: "POST"),
         { CFStubJourneyFixtures.bookStateStart }),
        (Route(path: "/book/me/books/b-atomic-habits/state", method: nil),
         { CFStubJourneyFixtures.bookStateGet }),
        (Route(path: "/book/me/books/b-atomic-habits/chapters/1/state", method: nil), { emptyOK }),
        (Route(path: "/book/books/b-atomic-habits", method: nil), { bookManifest }),

        // ── Chapter ───────────────────────────────────────────────────────────
        (Route(path: "/book/books/b-atomic-habits/chapters/1", method: nil), { CFStubJourneyFixtures.chapter }),
        (Route(path: "/book/books/b-atomic-habits/chapters/1/quiz", method: nil), { quiz }),

        // ── Quiz submission ───────────────────────────────────────────────────
        (Route(path: "/book/me/quiz/b-atomic-habits/1/submit", method: "POST"), { quizResult }),
        (Route(path: "/book/me/quiz/b-atomic-habits/1/check", method: "POST"), { checkResult }),
        (Route(path: "/book/me/quiz/b-atomic-habits/1/events", method: "POST"), { emptyOK }),

        // ── Chapter unlock ────────────────────────────────────────────────────
        (Route(path: "/book/me/chapters/b-atomic-habits/1/unlock", method: "POST"), { unlockOK }),

        // ── Progress ──────────────────────────────────────────────────────────
        (Route(path: "/book/me/progress", method: nil), { progress }),
        (Route(path: "/book/me/dashboard", method: nil), { dashboard }),
        (Route(path: "/book/me/streak", method: nil), { streak }),
        // The Profile tab's own social data, in the DEPLOYED shapes. The streak
        // and daily-goal entries do not depend on it (they are drawn in every
        // profile phase). `/book/me/progress` above stays in its non-deployed
        // shape, so the Books figure is honestly unknown in XCUI.
        (Route(path: "/book/me/profile", method: nil), { ownProfile }),
        (Route(path: "/book/me/badges", method: nil), { badges }),
        (Route(path: "/book/me/tier", method: "GET"), { tier }),
        (Route(path: "/book/me/flow-points", method: "GET"), { flowPoints }),
        // GET only: a prefix route with no method would also answer the accept
        // POST (`/book/me/pairs/accept/{code}`), the nudge POST and the pair
        // DELETE with the list body. Longest-prefix wins, so the invite POST
        // below is never shadowed by the list.
        (Route(path: "/book/me/pairs", method: "GET"), { pairs }),
        (Route(path: "/book/me/pairs/invite", method: "POST"), { pairInvite }),
        (Route(path: "/book/me/saved", method: nil), { savedBooks }),
        // The deck is empty unless a journey asks for one, so enabling the
        // review journey cannot change what every other test sees.
        (Route(path: "/book/me/reviews", method: nil), { dueReviewsIfRequested }),
        // Longest-prefix wins, so the grade POST for a specific card beats the
        // deck route above without depending on table order.
        (Route(path: "/book/me/reviews/", method: "POST"), { CFStubJourneyFixtures.reviewGradeAccepted }),
        (Route(path: "/book/me/notifications", method: nil), { emptyNotifications }),

        // ── Engagement surfaces (W2-SURFACES) ─────────────────────────────────
        // Deployed shapes (`ef6f6a7ee`), bodies below. Longest prefix wins, and
        // the longer item routes are listed before their shorter hubs anyway.
        // Nothing here celebrates: the event is not completed, and the badge
        // award (the first load treats it as already seen) is opt-in.
        (Route(path: "/book/me/shop", method: "GET"), { engagementShop }),
        (Route(path: "/book/me/journeys/j-habits/start", method: "POST"), { engagementJourneyStart }),
        (Route(path: "/book/me/journeys/j-habits", method: "GET"), { engagementJourneyDetail }),
        (Route(path: "/book/books/journeys", method: "GET"), { engagementJourneys }),
        (Route(path: "/book/me/events/autumn-sprint/join", method: "POST"), { engagementEventJoin }),
        (Route(path: "/book/me/events/autumn-sprint/progress", method: "GET"), { engagementEventProgress }),
        (Route(path: "/book/events/active", method: "GET"), { engagementActiveEvent }),
        (Route(path: "/book/me/commitments", method: "GET"), { engagementCommitments }),
        (Route(path: "/book/me/commitments", method: "POST"), { engagementCommitmentCreated }),
        (Route(path: "/book/me/books/b-atomic-habits/chapters/1/scenarios", method: "GET"), { engagementScenarios }),
        (Route(path: "/book/moderation/reports", method: "POST"), { engagementReportReceived }),

        // ── Reading session ───────────────────────────────────────────────────
        (Route(path: "/book/me/reading-sessions", method: "POST"), { emptyOK }),

        // ── Entitlement / billing ─────────────────────────────────────────────
        (Route(path: "/book/me/entitlements", method: "GET"), { entitlementFree }),
        (Route(path: "/book/me/billing/apple/verify", method: "POST"), { CFStubBillingFixtures.appleVerifyActive }),

        // ── Onboarding ───────────────────────────────────────────────────────
        (Route(path: "/book/me/onboarding", method: nil), { emptyOK }),

        // ── Search index ─────────────────────────────────────────────────────
        (Route(path: "/book/search-index", method: nil), { searchIndex }),

        // ── Core Spotlight / analytics ───────────────────────────────────────
        (Route(path: "/book/me/analytics", method: nil), { emptyOK }),
        (Route(path: "/book/me/devices", method: nil), { emptyOK }),

        // ── Settings ─────────────────────────────────────────────────────────
        (Route(path: "/book/me/settings", method: nil), { settings }),
    ]

    // MARK: - Response bodies

    private static let session = """
    {"loggedIn":true,"user":{"sub":"uitest-user-123","email":"test@chapterflow.com"}}
    """

    private static let me = """
    {"sub":"uitest-user-123","email":"test@chapterflow.com","displayName":"Test User"}
    """

    private static var catalog: String {
        """
    {"books":[{"bookId":"b-atomic-habits","title":"Atomic Habits","author":"James Clear","categories":["Productivity"],"tags":["habits"],"cover":{"emoji":"⚛️","color":"#2D6A4F"},"coverImage":"\(artworkURL)","variantFamily":"EMH","status":"published","latestVersion":3,"currentPublishedVersion":3,"updatedAt":"2024-01-15T10:00:00.000Z"},{"bookId":"b-deep-work","title":"Deep Work","author":"Cal Newport","categories":["Productivity"],"tags":["focus"],"cover":{"emoji":"🎯","color":"#1B4332"},"variantFamily":"PBC","status":"published","latestVersion":2,"currentPublishedVersion":2,"updatedAt":"2024-02-01T09:00:00.000Z"}]}
    """
    }

    private static var bookManifest: String {
        """
    {"bookId":"b-atomic-habits","title":"Atomic Habits","author":"James Clear","cover":{"emoji":"⚛️","color":"#2D6A4F"},"coverImage":"\(artworkURL)","categories":["Productivity"],"tags":["habits"],"variantFamily":"EMH","status":"published","latestVersion":3,"currentPublishedVersion":3,"updatedAt":"2024-01-15T10:00:00.000Z","chapters":[{"chapterId":"ch-ah-1","number":1,"title":"The Surprising Power of Atomic Habits","readingTimeMinutes":20,"isPreview":false},{"chapterId":"ch-ah-2","number":2,"title":"How Habits Shape Your Identity","readingTimeMinutes":18,"isPreview":false}],"chapterCount":2,"totalReadingTimeMinutes":38}
    """
    }

    private static var artworkURL: String {
        let rawToken = ProcessInfo.processInfo.environment["CF_STUB_ARTWORK_TOKEN"] ?? "default"
        let token = rawToken.filter { $0.isLetter || $0.isNumber }
        return "https://artwork.chapterflow.test\(artworkPathPrefix)\(token).png"
    }

    /// A generated fixture keeps the UI test independent from checked-in image assets
    /// while still exercising an actual PNG transport and decode path.
    private static let artworkPNG: Data = {
        let width = 84
        let height = 118
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return Data()
        }

        context.setFillColor(CGColor(red: 0.05, green: 0.22, blue: 0.17, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.96, green: 0.73, blue: 0.20, alpha: 1))
        context.fill(CGRect(x: 0, y: 82, width: width, height: 12))
        context.fill(CGRect(x: 14, y: 14, width: 12, height: 54))
        context.setFillColor(CGColor(red: 0.95, green: 0.93, blue: 0.84, alpha: 1))
        context.fill(CGRect(x: 36, y: 24, width: 34, height: 46))

        guard let image = context.makeImage() else { return Data() }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return Data()
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return Data() }
        return output as Data
    }()

    /// `GET /book/books/{bookId}/chapters/{n}/quiz` — a **fresh, unanswered
    /// attempt**, in the shape the deployed route actually returns.
    ///
    /// Read from the deployed backend at `ef6f6a7ee`:
    /// `app/app/api/book/books/[bookId]/chapters/[chapterNumber]/quiz/route.ts`
    /// answers with `buildQuizClientSession(...)` under a `quiz` key. For a
    /// reader with no stored quiz state and no attempts
    /// (`attemptsCount = 0`, `quizState = null`, `latestAttempt = null`) that
    /// builder emits, exactly: `status: "ready"`, `attemptNumber: 1`
    /// (`max(1, attemptsCount + 1)`), `nextAttemptNumber: 1`
    /// (`attemptsCount + 1`, non-null because the chapter is not passed),
    /// `attemptsCount: 0`, `failureStreak: 0`, `cooldownSeconds: 0`,
    /// `nextAttemptAvailableAt: null`, `highestScorePercent: 0`,
    /// `unlockedNextChapter: false`, `result: null`, `history: []`, and
    /// questions whose `selectedChoiceId` is `null` with **no**
    /// `correctChoiceId` and **no** `isCorrect` — the answer key is withheld
    /// from a `ready` attempt (quiz-session.ts, "H3 — answer-key leak"). It
    /// omits `latestAttemptAt`, and it emits neither `sessionId` nor `bookId`
    /// nor `tone`; the client reads none of the three off this session, and
    /// inventing them here is what let the fixture drift in the first place.
    ///
    /// **AX-02-F6.** The payload this replaces carried `sessionId`, `bookId`
    /// and `questions` and none of the attempt identity, so
    /// `QuizModel.sessionCanSubmit` — which requires `attemptNumber > 0`,
    /// `status == .ready` and `nextAttemptNumber == attemptNumber` — was false
    /// for every attempt, `QuizView.primaryAction` took its `.refresh` branch
    /// before the answers or connectivity were consulted, and the sticky
    /// control offered `Refresh quiz from the server` in every state. No client
    /// could submit this quiz, so the graded surface was unreachable on the one
    /// lane that controls the server. The fields below are the deployed ones,
    /// not the minimum that makes the branch flip.
    ///
    /// The `progress` envelope is the route's own too: it projects exactly
    /// `currentChapterNumber`, `unlockedThroughChapterNumber` and
    /// `completedChapters`.
    private static let quiz = """
    {"quiz":{"chapterId":"ch-ah-1","chapterNumber":1,"title":"The Surprising Power of Atomic Habits","passingScorePercent":80,"status":"ready","attemptNumber":1,"nextAttemptNumber":1,"attemptsCount":0,"failureStreak":0,"cooldownSeconds":0,"nextAttemptAvailableAt":null,"highestScorePercent":0,"unlockedNextChapter":false,"questions":[{"questionId":"q1","prompt":"What is the result of improving 1% every day for a year?","choices":[{"choiceId":"c1a","text":"You become approximately 37× better"},{"choiceId":"c1b","text":"You improve by 365%"},{"choiceId":"c1c","text":"You double your performance"},{"choiceId":"c1d","text":"You improve by 100%"}],"selectedChoiceId":null},{"questionId":"q2","prompt":"What does the book call the accumulation of tiny 1% improvements?","choices":[{"choiceId":"c2a","text":"The aggregation of marginal gains"},{"choiceId":"c2b","text":"The compound effect"},{"choiceId":"c2c","text":"The habit loop"},{"choiceId":"c2d","text":"Kaizen"}],"selectedChoiceId":null}],"result":null,"history":[]},"progress":{"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
    """

    /// `POST /book/me/quiz/{bookId}/{n}/submit` — the server’s grade for a
    /// **first attempt answered correctly**, in the shape the deployed route
    /// actually returns.
    ///
    /// Read from the deployed backend at `ef6f6a7ee`:
    /// `app/app/api/book/me/quiz/[bookId]/[chapterNumber]/submit/route.ts`
    /// answers with `completeLearningLoop(...)`, whose payload is the same
    /// `{quiz, progress}` envelope as the GET — `buildQuizClientSession`
    /// re-projected over the just-stored attempt — and **not** a flat result
    /// object. For a passing first attempt on a two-question quiz that projects
    /// `status: "passed"`, `attemptNumber: 1`, `nextAttemptNumber: null`,
    /// `attemptsCount: 1`, `highestScorePercent: 100`,
    /// `unlockedNextChapter: true`, every question carrying its
    /// `selectedChoiceId`, `correctChoiceId` and `isCorrect` (the answer key is
    /// revealed only once the attempt is no longer `ready`), and a `result`
    /// summary of `{attemptNumber, scorePercent, correctAnswers, totalQuestions,
    /// passed, submittedAt}` that is also the single `history` row. The
    /// `progress` envelope advances with the pass, exactly as
    /// `buildProgressAfterQuizPass` leaves it.
    ///
    /// **Surfaced by the AX-02-F6 fix, and the same defect one step on.** The
    /// payload this replaces was the flat legacy shape — `passed`,
    /// `scorePercent`, `questionResults`, `cooldownSeconds`,
    /// `nextEligibleAttemptAt`, `unlockedNextChapter` — which
    /// `QuizAttemptResult` still decodes, but which carries **no
    /// `correctCount` and no `totalQuestions`**. Both therefore defaulted to
    /// `0`, and `QuizResultView` announced a graded pass as
    /// `Quiz passed. Score: 100 percent. 0 of 0 correct. Next chapter unlocked`
    /// — a count the fixture never stated, displayed as though it had been
    /// measured. It was unreachable before this package because no client could
    /// submit this quiz at all; the journey reached it on the first run that
    /// got past the submit.
    private static let quizResult = """
    {"quiz":{"chapterId":"ch-ah-1","chapterNumber":1,"title":"The Surprising Power of Atomic Habits","passingScorePercent":80,"status":"passed","attemptNumber":1,"nextAttemptNumber":null,"attemptsCount":1,"failureStreak":0,"cooldownSeconds":0,"nextAttemptAvailableAt":null,"highestScorePercent":100,"unlockedNextChapter":true,"latestAttemptAt":"2026-01-01T00:00:00.000Z","questions":[{"questionId":"q1","prompt":"What is the result of improving 1% every day for a year?","choices":[{"choiceId":"c1a","text":"You become approximately 37× better"},{"choiceId":"c1b","text":"You improve by 365%"},{"choiceId":"c1c","text":"You double your performance"},{"choiceId":"c1d","text":"You improve by 100%"}],"selectedChoiceId":"c1a","correctChoiceId":"c1a","isCorrect":true},{"questionId":"q2","prompt":"What does the book call the accumulation of tiny 1% improvements?","choices":[{"choiceId":"c2a","text":"The aggregation of marginal gains"},{"choiceId":"c2b","text":"The compound effect"},{"choiceId":"c2c","text":"The habit loop"},{"choiceId":"c2d","text":"Kaizen"}],"selectedChoiceId":"c2a","correctChoiceId":"c2a","isCorrect":true}],"result":{"attemptNumber":1,"scorePercent":100,"correctAnswers":2,"totalQuestions":2,"passed":true,"submittedAt":"2026-01-01T00:00:00.000Z"},"history":[{"attemptNumber":1,"scorePercent":100,"correctAnswers":2,"totalQuestions":2,"passed":true,"submittedAt":"2026-01-01T00:00:00.000Z"}]},"progress":{"currentChapterNumber":2,"unlockedThroughChapterNumber":2,"completedChapters":[1]}}
    """

    private static let checkResult = """
    {"questionId":"q1","isCorrect":true,"correctChoiceId":"c1a"}
    """

    private static let unlockOK = """
    {"unlocked":true,"chapterNumber":2}
    """

    private static let progress = """
    {"progress":[{"bookId":"b-atomic-habits","currentChapterNumber":1,"totalChapters":2,"completedChapterCount":0,"lastReadAt":null}]}
    """

    private static let searchIndex = """
    {"books":[]}
    """

    /// `GET /book/me/dashboard` — the DEPLOYED web aggregate, no `dashboard`
    /// key: backend `ef6f6a7ee` `app/app/api/book/me/dashboard/route.ts:131-148`.
    ///
    /// `readingDays` is the only source of reading minutes that route has. Rows
    /// are `_lib/book-metrics-repo.ts:133-159` (`{userId, dayKey, totalActiveMs,
    /// updatedAt, lastActivityAt}`) and `dayKey` is `yyyy-MM-dd` in UTC
    /// (`me/reading-sessions/route.ts:28-35,59`), so the one row here is keyed to
    /// the CURRENT UTC day, computed when the request is answered: 720000 ms,
    /// which the app must state as 12 minutes. `entitlement` is `null` and the
    /// other collections are empty arrays, both values the route can send.
    ///
    /// `CF_STUB_READING_HISTORY_OFF=1` is the reader who turned reading history
    /// off: the route then sends `settings.privacy.saveReadingHistory: false`
    /// and forces `readingDays` to `[]` (`route.ts:124-140`), and the app must
    /// say the minutes are unknown, not zero.
    private static var dashboard: String {
        let historyOff = ProcessInfo.processInfo.environment["CF_STUB_READING_HISTORY_OFF"] == "1"
        let day = utcDayKey(Date())
        let rows = historyOff ? "" : """
        {"userId":"uitest-user-123","dayKey":"\(day)","totalActiveMs":720000,"updatedAt":"\(day)T00:00:01.000Z","lastActivityAt":"\(day)T00:00:01.000Z"}
        """
        return """
        {"catalog":[],"entitlement":null,"profile":null,"settings":{"privacy":{"saveReadingHistory":\(!historyOff)}},"progress":[],"bookStates":[],"chapterStates":[],"saved":[],"readingDays":[\(rows)],"badgeAwards":[],"insightPointsBalance":120,"partial":false,"warnings":[]}
        """
    }

    /// `yyyy-MM-dd` for `date` in UTC, the server's reading-day key space.
    private static func utcDayKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// `GET /book/me/profile` (and the `PATCH` answer) — the DEPLOYED shape,
    /// `buildProfileResponse`, `me/profile/route.ts:272-293`, `identity` from
    /// `_lib/identity.ts:44-56` (`source:"profile"`). No figure and no avatar
    /// emoji: the route sends neither. The name is what journeys look for.
    private static let ownProfile = """
    {"profile":{"displayName":"Journey Reader"},"identity":{"sub":"stub-reader","email":null,"emailVerified":false,"displayName":"Journey Reader","authDisplayName":null,"profileDisplayName":"Journey Reader","givenName":null,"familyName":null,"preferredUsername":null,"source":"profile"},"inferredLocation":null,"updatedAt":"2026-07-09T10:00:00.000Z"}
    """

    /// `GET /book/me/badges` — the DEPLOYED `{awards}` body
    /// (`me/badges/route.ts:29-35`, rows `_lib/book-metrics-repo.ts:161-187`):
    /// none, unless `CF_STUB_BADGE_EARNED=1` (one award, named by the catalog).
    private static var badges: String {
        guard ProcessInfo.processInfo.environment["CF_STUB_BADGE_EARNED"] == "1" else { return #"{"awards":[]}"# }
        return #"{"awards":[{"userId":"uitest-user-123","badgeId":"first-chapter","earnedAt":"2026-09-20T10:00:00.000Z","updatedAt":"2026-09-20T10:00:00.000Z"}]}"#
    }

    /// `GET /book/me/tier` — the DEPLOYED body, `me/tier/route.ts:23-34`,
    /// fields from `computeTierProgress`, `_lib/tier-repo.ts:394-420`, and the
    /// first two of the five `TIER_DEFINITIONS` (`:27-75`).
    private static let tier = """
    {"currentTier":"reader","currentTierDisplay":"Reader","loopsCompleted":1,"avgQuizScore":80,"categoriesExplored":1,"nextTier":{"name":"analyst","displayName":"Analyst","loopsRequired":25,"loopsRemaining":24,"loopsPercent":4,"avgScoreRequired":70,"avgScoreMet":true,"categoriesRequired":2,"categoriesRemaining":1,"categoriesPercent":50},"tiers":[{"name":"reader","displayName":"Reader","loopsRequired":0,"avgScoreRequired":0,"categoriesRequired":0,"identityStatement":"I'm engaging with ideas","reached":true},{"name":"analyst","displayName":"Analyst","loopsRequired":25,"avgScoreRequired":70,"categoriesRequired":2,"identityStatement":"I understand what I read","reached":false}]}
    """

    /// `GET /book/me/flow-points` — the DEPLOYED body,
    /// `me/flow-points/route.ts:83-133` (the Profile reads `summary.balance`).
    private static let flowPoints = """
    {"summary":{"balance":120,"lifetimeEarned":120,"lifetimeSpent":0,"rewardReadyCount":0,"nextReward":null},"rewards":[],"recentTransactions":[],"referral":{"code":"STUBREF1","path":"/ref/STUBREF1","pendingInvites":0,"activatedInvites":0,"proInvites":0,"activationPointsEarned":0,"proPointsEarned":0},"waysToEarn":[]}
    """

    /// `GET /book/me/pairs` — the DEPLOYED body, `me/pairs/route.ts:10-21`: no
    /// active pair, so the partners list is empty and offers an invite.
    ///
    /// `CF_STUB_PARTNER_HIDDEN=1` is the partner who turned every toggle off:
    /// one active pair in the V1-02 shape (``CFStubJourneyFixtures/pairsPartnerHidden``),
    /// which the partner journey must show as hidden, never as 0. Off by default.
    private static var pairs: String {
        guard ProcessInfo.processInfo.environment["CF_STUB_PARTNER_HIDDEN"] == "1" else {
            return #"{"pair":null,"partner":null}"#
        }
        return CFStubJourneyFixtures.pairsPartnerHidden
    }

    /// `POST /book/me/pairs/invite` — the DEPLOYED body,
    /// `me/pairs/invite/route.ts:23-27`. Journeys look for this `inviteCode`.
    private static let pairInvite = """
    {"inviteCode":"STUB2345","inviteUrl":"https://app.chapterflow.ca/pair/STUB2345","expiresAt":"2099-01-01T00:00:00.000Z"}
    """

    /// `GET /book/me/streak` — the DEPLOYED flat body:
    /// `app/app/api/book/me/streak/route.ts:29-43` (`shieldsHeld` from
    /// `streak.streakShieldsHeld`; `nextMilestone` from `STREAK_MILESTONES`,
    /// `_lib/streak-repo.ts:35-44`, which counts 3 days as a milestone).
    ///
    /// `lastActiveDate` is a FIXED PAST day on purpose. The milestone overlay is
    /// mounted in the authenticated shell now, and a streak that was active
    /// "today" would be eligible to cover the screen in every journey; a past
    /// date never is. `currentStreak` 3 is also not a client milestone
    /// (`streakMilestoneDays`).
    private static let streak = """
    {"currentStreak":3,"longestStreak":7,"lastActiveDate":"2024-01-15","shieldsHeld":1,"consistencyScore":40,"nextMilestone":{"days":7,"ip":50,"daysRemaining":4},"milestonesReached":[3]}
    """

    /// `GET /book/me/reviews?mode=stats` — the DEPLOYED body:
    /// `app/app/api/book/me/reviews/route.ts:27-31` returns `{stats}` from
    /// `getReviewStats` (`_lib/fsrs-repo.ts:290-317`). `dueCards` is the total
    /// due count, so it agrees with the deck ``dueReviewsIfRequested`` serves:
    /// none by default, both cards of a journey deck when one is requested.
    private static var reviewStats: String {
        guard ProcessInfo.processInfo.environment["CF_STUB_REVIEWS_DUE"] == "1" else {
            return #"{"stats":{"totalCards":0,"dueCards":0,"avgRetrievability":0,"bookIds":[]}}"#
        }
        return #"{"stats":{"totalCards":2,"dueCards":2,"avgRetrievability":0.89,"bookIds":["b-atomic-habits"]}}"#
    }

    private static let savedBooks = """
    {"savedBookIds":[]}
    """

    private static let emptyReviews = """
    {"reviews":[],"nextDueAt":null}
    """

    /// `CF_STUB_REVIEWS_DUE=1` serves a two-card journey deck; every other
    /// launch keeps the empty deck the rest of the suite was written against.
    ///
    /// The refusal journey gets a deck of its own (`CF_STUB_REVIEW_GRADE_REFUSED`),
    /// because it is the one journey that deliberately ends with grades still on
    /// the device — see ``CFStubJourneyFixtures/reviewsDeckRefused``. Two
    /// journeys grading the same card ids would make each one's result depend on
    /// which ran first.
    private static var dueReviewsIfRequested: String {
        let environment = ProcessInfo.processInfo.environment
        guard environment["CF_STUB_REVIEWS_DUE"] == "1" else { return emptyReviews }
        return environment["CF_STUB_REVIEW_GRADE_REFUSED"] == "1"
            ? CFStubJourneyFixtures.reviewsDeckRefused
            : CFStubJourneyFixtures.reviewsDeckDue
    }

    private static let emptyNotifications = """
    {"notifications":[]}
    """

    // MARK: - Engagement surfaces (W2-SURFACES; deployed backend `ef6f6a7ee`)

    /// `GET /book/me/shop` — `me/shop/route.ts:57-94` (`type` from `personalization-catalog.ts:6`).
    private static let engagementShop = #"{"items":[{"id":"obsidian","name":"Obsidian","description":"Pure black tones with subtle geometric patterns.","type":"theme","ipCost":400,"tierGate":null,"meetsTierGate":true,"affordable":false},{"id":"frame-analyst","name":"Analyst Frame","description":"A frame for analysts.","type":"frame","ipCost":150,"tierGate":"analyst","meetsTierGate":false,"affordable":false}],"giftAFriend":{"id":"gift_friend_pro_week","name":"Gift a Friend 1 Week Pro","description":"Give a friend a free week of Pro access.","ipCost":800,"repeatable":true,"availableToAll":true,"affordable":false},"balance":120,"currentTier":"reader"}"#

    private static let engagementJourneyDefinition = ##""journeyId":"j-habits","title":"Habits That Stick","description":"Build habits that last.","category":"productivity","difficulty":"beginner","estimatedWeeks":4,"badge":{"badgeId":"journey-habits","name":"Habit Architect","icon":"repeat"},"bonusIP":300,"coverGradient":["#2D6A4F","#1B4332"]"##

    /// `GET /book/books/journeys` — `books/journeys/route.ts:13-27` (definitions, no `progress` until started).
    private static var engagementJourneys: String {
        #"{"journeys":[{"# + engagementJourneyDefinition + #","books":[{"bookId":"b-atomic-habits","order":1,"reason":"Start with the system."}]}]}"#
    }

    /// `GET /book/me/journeys/{id}` — `me/journeys/[journeyId]/route.ts:15-61`; not started, so no `progress`.
    private static var engagementJourneyDetail: String {
        #"{"journey":{"# + engagementJourneyDefinition + #","books":[{"bookId":"b-atomic-habits","order":1,"reason":"Start with the system.","title":"Atomic Habits","author":"James Clear","coverImage":null,"category":"Productivity","completed":false}]}}"#
    }

    /// `POST /book/me/journeys/{id}/start` — `start/route.ts:39-40`: the flat progress item.
    private static let engagementJourneyStart = #"{"journey":{"userId":"uitest-user-123","journeyId":"j-habits","startedAt":"2026-09-26T12:00:00.000Z","currentBookIndex":0,"completedBookIds":[],"completedAt":null,"createdAt":"2026-09-26T12:00:00.000Z","updatedAt":"2026-09-26T12:00:00.000Z"},"started":true}"#

    /// `GET /book/events/active` — `events/active/route.ts:16-43`, `_lib/types.ts:1059-1070`; not joined.
    private static let engagementActiveEvent = #"{"events":[{"eventId":"autumn-sprint","title":"Autumn Sprint","description":"Read ten chapters before the leaves fall.","startDate":"2026-09-15T00:00:00.000Z","endDate":"2099-10-15T00:00:00.000Z","books":["b-atomic-habits"],"dailyChapterTarget":2,"targetChapters":10,"badge":{"badgeId":"event-autumn","name":"Autumn Reader","icon":"leaf"},"bonusIP":200}]}"#

    private static let engagementParticipation = #"{"userId":"uitest-user-123","eventId":"autumn-sprint","joinedAt":"2026-09-26T12:00:00.000Z","dailyProgress":{},"totalChaptersCompleted":0,"completed":false,"completedAt":null,"badgeAwarded":false,"ipBonusAwarded":false,"createdAt":"2026-09-26T12:00:00.000Z","updatedAt":"2026-09-26T12:00:00.000Z"}"#

    /// `POST /book/me/events/{id}/join` — `join/route.ts:13-42` (`types.ts:1079-1091`).
    private static var engagementEventJoin: String { #"{"participation":"# + engagementParticipation + #","isNew":true}"# }

    /// `GET /book/me/events/{id}/progress` — `progress/route.ts:12-25`.
    private static var engagementEventProgress: String { #"{"progress":"# + engagementParticipation + "}" }

    private static let engagementCommitment = #"{"userId":"uitest-user-123","commitmentId":"c-ah-2","bookId":"b-atomic-habits","chapterNumber":2,"ifThenPlan":"If I pour my coffee, then I read one page.","commitDate":"2026-09-25T12:00:00.000Z","followUpDate":"2099-09-28T12:00:00.000Z","followUpDays":3,"status":"active","followThroughReflection":null,"followThroughSubmittedAt":null,"ipAwarded":0,"notificationSentAt":null,"createdAt":"2026-09-25T12:00:00.000Z","updatedAt":"2026-09-25T12:00:00.000Z"}"#

    /// `GET /book/me/commitments` — `me/commitments/route.ts:83-97` (`_lib/types.ts:821-838`): one, for chapter 2.
    private static var engagementCommitments: String { #"{"commitments":["# + engagementCommitment + "]}" }

    /// `POST /book/me/commitments` — `route.ts:79`.
    private static var engagementCommitmentCreated: String { #"{"commitment":"# + engagementCommitment + #","created":true}"# }

    /// `GET /book/me/books/{id}/chapters/{n}/scenarios` — `scenarios/route.ts:121-146`.
    private static let engagementScenarios = #"{"approvedScenarios":[{"id":"community-sub-7","title":"Two-minute start","scope":"work","scenario":"Before opening email I set a two-minute timer and start the report.","whatToDo":"Start the hardest task for two minutes.","whyItMatters":"Starting is the habit; the rest follows."}],"mySubmissions":[{"submissionId":"sub-1","title":"Shoes by the door","scenario":"I leave my running shoes by the door every night so the morning run starts itself.","whatToDo":"Make the cue obvious the night before.","whyItMatters":"Environment beats motivation.","scope":"personal","status":"approved","createdAt":"2026-09-20T10:00:00.000Z","reviewedAt":"2026-09-20T10:05:00.000Z"}],"points":120}"#

    /// `POST /book/moderation/reports` — W0-BE-MODERATION `moderation/reports/route.ts:20-30` (201 there).
    private static let engagementReportReceived = #"{"reportId":"r-stub-1","status":"received"}"#

    private static let entitlementFree = """
    {"entitlement":{"plan":"FREE","proStatus":null,"proSource":null,"freeBookSlots":2,"unlockedBookIds":["b-atomic-habits"],"unlockedBooksCount":1,"remainingFreeStarts":1,"currentPeriodEnd":null,"cancelAtPeriodEnd":null,"licenseKey":null,"licenseExpiresAt":null},"paywall":{"price":"$9.99/month","pricingTiers":[{"id":"pro_monthly","name":"Monthly","price":"$9.99","period":"month","isPopular":false},{"id":"pro_annual","name":"Annual","price":"$79.99","period":"year","isPopular":true}],"benefits":["Unlimited books","All depth variants","Priority support"]}}
    """

    private static let entitlementPro = """
    {"entitlement":{"plan":"PRO","proStatus":"active","proSource":"apple","freeBookSlots":999,"unlockedBookIds":[],"unlockedBooksCount":0,"remainingFreeStarts":999,"currentPeriodEnd":"2027-01-01T00:00:00Z","cancelAtPeriodEnd":false,"licenseKey":null,"licenseExpiresAt":null},"paywall":null}
    """

    private static let settings = """
    {"tone":"direct","depthVariant":"medium","notificationsEnabled":true,"reminderTime":"09:00","timezone":"America/Toronto"}
    """

    private static let emptyOK = """
    {}
    """
}
// swiftlint:enable line_length
#endif
