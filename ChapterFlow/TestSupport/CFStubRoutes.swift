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

    nonisolated static func response(for path: String, method: String) -> Response? {
        if let refusal = reviewGradeRefusal(for: path, method: method) {
            return refusal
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
        // The Profile tab's own data. Without these two the tab is an error
        // screen in every hermetic run, so nothing reachable FROM it — the
        // streak and daily-goal routes included — could be journeyed at all.
        (Route(path: "/book/me/profile", method: nil), { ownProfile }),
        (Route(path: "/book/me/badges", method: nil), { badges }),
        (Route(path: "/book/me/saved", method: nil), { savedBooks }),
        // The deck is empty unless a journey asks for one, so enabling the
        // review journey cannot change what every other test sees.
        (Route(path: "/book/me/reviews", method: nil), { dueReviewsIfRequested }),
        // Longest-prefix wins, so the grade POST for a specific card beats the
        // deck route above without depending on table order.
        (Route(path: "/book/me/reviews/", method: "POST"), { CFStubJourneyFixtures.reviewGradeAccepted }),
        (Route(path: "/book/me/notifications", method: nil), { emptyNotifications }),

        // ── Reading session ───────────────────────────────────────────────────
        (Route(path: "/book/me/reading-sessions", method: "POST"), { emptyOK }),

        // ── Entitlement / billing ─────────────────────────────────────────────
        (Route(path: "/book/me/entitlements", method: "GET"), { entitlementFree }),
        (Route(path: "/book/me/billing/apple/verify", method: "POST"), { entitlementPro }),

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

    /// `GET /book/me/dashboard`, canonical `{dashboard: Dashboard}` shape.
    ///
    /// The previous body used none of the keys either the canonical shape or
    /// the deployed web aggregate defines, so `DashboardResponse` fell through
    /// to its adapter and every counter decoded as zero — a hermetic app whose
    /// goal ring, flow points and reading minutes were all placeholder zeros,
    /// which no journey could tell apart from a screen that failed to load.
    private static let dashboard = """
    {"dashboard":{"currentStreak":3,"longestStreak":7,"todayReadingMinutes":12,"weeklyGoalMinutes":100,"weeklyReadMinutes":45,"booksStarted":1,"booksCompleted":0,"flowPoints":120,"tier":"Explorer","tierProgress":0.25,"dueReviewCount":0,"continueBook":null}}
    """

    /// `GET /book/me/profile`, canonical `{profile: OwnProfile}` shape. The
    /// streak here matches ``streak`` so the Profile stat and the streak screen
    /// it opens cannot disagree by construction.
    private static let ownProfile = """
    {"profile":{"userId":"stub-reader","displayName":"Journey Reader","avatarEmoji":"📚","tier":"reader","tierProgress":0.25,"currentStreak":3,"longestStreak":7,"booksFinished":1,"flowPoints":120,"badgeCount":0}}
    """

    private static let badges = """
    {"badges":[]}
    """

    private static let streak = """
    {"currentStreak":3,"longestStreak":7,"lastStreakDate":"2024-01-15T00:00:00.000Z","streakGoal":7,"todayCompleted":false}
    """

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
