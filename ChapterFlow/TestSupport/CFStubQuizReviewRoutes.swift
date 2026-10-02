#if DEBUG
import Foundation

// swiftlint:disable line_length
/// The hermetic quiz and review overlay for XCUITests (W3-QUIZ-REVIEW).
///
/// ``CFStubURLProtocol`` asks it before ``CFStubRoutes``. With every knob off it
/// answers `nil` for EVERY request, so no other journey's server changes.
///
/// Knobs:
///  • `CF_STUB_QUIZ_FAILS=1` — the chapter-1 quiz submit is graded as a FAIL
///    (50 percent, 1 of 2) with a cooldown of `CF_STUB_QUIZ_COOLDOWN_SECONDS`
///    (default 5, the deployed base is 60: `quiz-session.ts:67`). Afterwards the
///    quiz GET answers the way the deployed route does for that stored attempt:
///    the `cooldown` session carrying its `quiz.result` block while the cooldown
///    runs, then a fresh `ready` attempt 2 with `result: null` once it is over
///    (`buildQuizClientSession`, `quiz-session.ts:380-509`). Before the first
///    submit the GET is the table's own fresh attempt (`nil` here).
///  • `CF_STUB_REVIEWS_HAS_MORE=1` (with `CF_STUB_REVIEWS_DUE=1`) — a reader
///    with 21 due cards. `GET /book/me/reviews` answers the deployed due-mode
///    envelope (`me/reviews/route.ts:72-91`): the first 20 STILL-DUE cards as
///    `cards`/`items`, `count` = the page length, `hasMore`, `nextCursor`. A
///    grade POST takes its card out of the due set, as `recordReview` schedules
///    it ahead, so a re-read returns the cards still due. `?mode=stats` answers
///    the same set's total (`:28-31`).
///
/// The state that makes the server answer differently after a submit or a grade
/// lives in this process only: each app launch starts a new server.
nonisolated enum CFStubQuizReviewRoutes {

    static let quizFailsKey = "CF_STUB_QUIZ_FAILS"
    static let quizCooldownKey = "CF_STUB_QUIZ_COOLDOWN_SECONDS"
    static let reviewsHasMoreKey = "CF_STUB_REVIEWS_HAS_MORE"

    static func response(for path: String, method: String, query: String?) -> CFStubRoutes.Response? {
        let environment = ProcessInfo.processInfo.environment
        if environment[quizFailsKey] == "1", let answer = quizResponse(path: path, method: method) {
            return answer
        }
        if environment[reviewsHasMoreKey] == "1", environment["CF_STUB_REVIEWS_DUE"] == "1",
           let answer = reviewsResponse(path: path, method: method, query: query) {
            return answer
        }
        return nil
    }

    // MARK: - Server state for this process

    private final class Ledger: @unchecked Sendable {
        private let lock = NSLock()
        private var failedSubmitAt: Date?
        private var gradedCardIDs: Set<String> = []

        func recordFailedSubmit(at date: Date) {
            lock.lock(); defer { lock.unlock() }
            failedSubmitAt = date
        }

        var lastFailedSubmit: Date? {
            lock.lock(); defer { lock.unlock() }
            return failedSubmitAt
        }

        func recordGrade(_ cardId: String) {
            lock.lock(); defer { lock.unlock() }
            gradedCardIDs.insert(cardId)
        }

        var graded: Set<String> {
            lock.lock(); defer { lock.unlock() }
            return gradedCardIDs
        }
    }

    private static let ledger = Ledger()

    // MARK: - Quiz (CF_STUB_QUIZ_FAILS)

    private static let quizPath = "/book/books/b-atomic-habits/chapters/1/quiz"
    private static let submitPath = "/book/me/quiz/b-atomic-habits/1/submit"

    private static var cooldownSeconds: Int {
        let raw = ProcessInfo.processInfo.environment[quizCooldownKey] ?? "5"
        return min(max(Int(raw) ?? 5, 1), 600)
    }

    private static func quizResponse(path: String, method: String) -> CFStubRoutes.Response? {
        if method == "POST", path == submitPath {
            let now = Date()
            ledger.recordFailedSubmit(at: now)
            return json(cooldownQuizBody(failedAt: now, remaining: cooldownSeconds))
        }
        guard method == "GET", path == quizPath, let failedAt = ledger.lastFailedSubmit else { return nil }
        let eligibleAt = failedAt.addingTimeInterval(TimeInterval(cooldownSeconds))
        // `remainingCooldownSeconds` (`quiz-session.ts:98-102`): ceil, never negative.
        let remaining = max(0, Int(eligibleAt.timeIntervalSinceNow.rounded(.up)))
        return json(remaining > 0
            ? cooldownQuizBody(failedAt: failedAt, remaining: remaining)
            : readyAfterCooldownBody(failedAt: failedAt))
    }

    /// The stored failed attempt: q1 answered `c1b` (wrong), q2 answered `c2a`
    /// (right). The journey answers exactly that, so the review it is shown is
    /// the attempt it made.
    private static func cooldownQuizBody(failedAt: Date, remaining: Int) -> String {
        let submitted = iso(failedAt)
        let eligible = iso(failedAt.addingTimeInterval(TimeInterval(cooldownSeconds)))
        return """
        {"quiz":{"chapterId":"ch-ah-1","chapterNumber":1,"title":"The Surprising Power of Atomic Habits","passingScorePercent":80,"status":"cooldown","attemptNumber":1,"nextAttemptNumber":2,"attemptsCount":1,"failureStreak":1,"cooldownSeconds":\(remaining),"nextAttemptAvailableAt":"\(eligible)","highestScorePercent":50,"unlockedNextChapter":false,"latestAttemptAt":"\(submitted)","questions":[{"questionId":"q1","prompt":"What is the result of improving 1% every day for a year?","choices":\(q1Choices),"selectedChoiceId":"c1b","correctChoiceId":"c1a","isCorrect":false},{"questionId":"q2","prompt":"What does the book call the accumulation of tiny 1% improvements?","choices":\(q2Choices),"selectedChoiceId":"c2a","correctChoiceId":"c2a","isCorrect":true}],"result":\(failedSummary(submitted)),"history":[\(failedSummary(submitted))]},"progress":{"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
        """
    }

    /// The same reader once the cooldown has passed: attempt 2 is `ready`, the
    /// answer key is withheld again, and `result` is `null` (`:489-490`).
    private static func readyAfterCooldownBody(failedAt: Date) -> String {
        let submitted = iso(failedAt)
        let eligible = iso(failedAt.addingTimeInterval(TimeInterval(cooldownSeconds)))
        return """
        {"quiz":{"chapterId":"ch-ah-1","chapterNumber":1,"title":"The Surprising Power of Atomic Habits","passingScorePercent":80,"status":"ready","attemptNumber":2,"nextAttemptNumber":2,"attemptsCount":1,"failureStreak":1,"cooldownSeconds":0,"nextAttemptAvailableAt":"\(eligible)","highestScorePercent":50,"unlockedNextChapter":false,"latestAttemptAt":"\(submitted)","questions":[{"questionId":"q1","prompt":"What is the result of improving 1% every day for a year?","choices":\(q1Choices),"selectedChoiceId":null},{"questionId":"q2","prompt":"What does the book call the accumulation of tiny 1% improvements?","choices":\(q2Choices),"selectedChoiceId":null}],"result":null,"history":[\(failedSummary(submitted))]},"progress":{"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
        """
    }

    private static func failedSummary(_ submittedAt: String) -> String {
        #"{"attemptNumber":1,"scorePercent":50,"correctAnswers":1,"totalQuestions":2,"passed":false,"submittedAt":"\#(submittedAt)"}"#
    }

    private static let q1Choices = #"[{"choiceId":"c1a","text":"You become approximately 37× better"},{"choiceId":"c1b","text":"You improve by 365%"},{"choiceId":"c1c","text":"You double your performance"},{"choiceId":"c1d","text":"You improve by 100%"}]"#

    private static let q2Choices = #"[{"choiceId":"c2a","text":"The aggregation of marginal gains"},{"choiceId":"c2b","text":"The compound effect"},{"choiceId":"c2c","text":"The habit loop"},{"choiceId":"c2d","text":"Kaizen"}]"#

    // MARK: - Reviews (CF_STUB_REVIEWS_HAS_MORE)

    /// Twenty-one due cards: one more than the deployed default page
    /// (`REVIEWS_DEFAULT_PAGE_SIZE`, `me/reviews/route.ts:13`), so the first read
    /// is a full page with `hasMore: true`.
    static let dueCardTotal = 21
    private static let pageSize = 20
    private static let reviewsPath = "/book/me/reviews"
    private static let gradePrefix = "/book/me/reviews/"

    static func cardId(_ index: Int) -> String {
        String(format: "card-more-%02d", index)
    }

    static func front(_ index: Int) -> String {
        "More-due review \(index): what is still due?"
    }

    private static func reviewsResponse(path: String, method: String, query: String?) -> CFStubRoutes.Response? {
        if method == "POST", path.hasPrefix(gradePrefix) {
            let cardId = String(path.dropFirst(gradePrefix.count))
            guard let index = (1...dueCardTotal).first(where: { Self.cardId($0) == cardId }) else { return nil }
            ledger.recordGrade(cardId)
            return json(#"{"card":\#(card(index, dueAt: "2099-01-01T00:00:00.000Z", reps: 4))}"#)
        }
        guard method == "GET", path == reviewsPath else { return nil }
        let graded = ledger.graded
        let due = (1...dueCardTotal).filter { !graded.contains(cardId($0)) }
        let items = URLComponents(string: "?" + (query ?? ""))?.queryItems ?? []
        if items.contains(where: { $0.name == "mode" && $0.value == "stats" }) {
            return json(#"{"stats":{"totalCards":\#(dueCardTotal),"dueCards":\#(due.count),"avgRetrievability":0.9,"bookIds":["b-atomic-habits"]}}"#)
        }
        let page = Array(due.prefix(pageSize))
        let hasMore = due.count > page.count
        let cards = page.map { card($0, dueAt: dueAt($0), reps: 3) }.joined(separator: ",")
        let nextCursor = page.last.flatMap { last in hasMore ? cursor(offset: page.count, last: last) : nil }
            .map { "\"\($0)\"" } ?? "null"
        return json(#"{"cards":[\#(cards)],"count":\#(page.count),"items":[\#(cards)],"nextCursor":\#(nextCursor),"hasMore":\#(hasMore)}"#)
    }

    /// Fixed points far in the past, one minute apart, so every card is due on
    /// any machine at any hour and the order is the deployed `dueAt` order.
    private static func dueAt(_ index: Int) -> String {
        String(format: "2020-01-01T00:%02d:00.000Z", index)
    }

    /// The deployed card row plus `retrievability` (`me/reviews/route.ts:85-89`).
    private static func card(_ index: Int, dueAt: String, reps: Int) -> String {
        #"{"userId":"uitest-user-123","cardId":"\#(cardId(index))","bookId":"b-atomic-habits","chapterNumber":1,"front":"\#(front(index))","back":"More-due answer \#(index): reviewed.","stability":5.2,"difficulty":5,"elapsedDays":3,"scheduledDays":4,"reps":\#(reps),"lapses":0,"state":"review","dueAt":"\#(dueAt)","lastReviewAt":"2019-12-28T00:00:00.000Z","createdAt":"2019-12-01T00:00:00.000Z","updatedAt":"2019-12-28T00:00:00.000Z","retrievability":0.9}"#
    }

    /// `encodeListCursor({offset, id, createdAt})` (`list-pagination-core.ts:164-174`,
    /// keyed by `cardId`/`createdAt` per `me/reviews/route.ts:16`):
    /// base64url JSON. The app never sends it back; it is here because the
    /// deployed body carries it.
    private static func cursor(offset: Int, last: Int) -> String {
        let payload = #"{"offset":\#(offset),"id":"\#(cardId(last))","createdAt":"2019-12-01T00:00:00.000Z"}"#
        return Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Helpers

    private static func json(_ body: String) -> CFStubRoutes.Response {
        CFStubRoutes.Response(
            statusCode: 200,
            body: Data(body.utf8),
            contentType: "application/json",
            cachePolicy: .notAllowed
        )
    }

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
// swiftlint:enable line_length
#endif
