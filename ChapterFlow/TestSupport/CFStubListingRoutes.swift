#if DEBUG
import Foundation

// swiftlint:disable line_length
/// The library the App Store listing images are taken with.
///
/// Enabled only by `CF_STUB_LISTING=1`, which only `AppStoreScreenshotTests`
/// sets. Without it every request gets `nil` here and the answer it always got,
/// so no other test sees this data. ``CFStubURLProtocol`` asks this overlay
/// before the other routes; what it does not serve falls through to them.
///
/// The books are three works whose originals are in the public domain. Their
/// values are those of `prod_catalog.json` (ModelsTests), without a cover
/// address, so the app draws its own covers. Titles, times, the chapter, the
/// quiz and the review cards are ChapterFlow's own text from the published
/// Meditations package, in the shapes the server sends.
///
/// One reader, told the same way on every screen: chapters 1 and 2 of Meditations
/// are passed, chapter 3 is next, six cards are due, and today is the fifth day
/// of reading in a row.
nonisolated enum CFStubListingRoutes {

    static let environmentKey = "CF_STUB_LISTING"

    static func response(for path: String, method: String, query: String?) -> CFStubRoutes.Response? {
        guard ProcessInfo.processInfo.environment[environmentKey] == "1", method == "GET",
              let body = body(for: path, query: query),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return CFStubRoutes.Response(statusCode: 200, body: data, contentType: "application/json", cachePolicy: .notAllowed)
    }

    private static func body(for path: String, query: String?) -> [String: Any]? {
        switch path {
        case "/book/books": ["books": books]
        case "/book/books/\(bookId)": ["book": bookDetail]
        case "/book/books/\(bookId)/chapters/\(chapterNumber)": chapter
        case "/book/books/\(bookId)/chapters/\(chapterNumber)/quiz": quiz
        case "/book/me/books/\(bookId)/state": bookState
        case "/book/me/progress": progress
        case "/book/me/dashboard": dashboard
        case "/book/me/streak": streak
        case "/book/me/reviews": query?.contains("mode=stats") == true ? reviewStats : dueReviews
        case "/book/me/entitlements": entitlement
        default: nil
        }
    }

    // MARK: - Catalog

    private static let bookId = "meditations"

    private static var books: [[String: Any]] {
        [
            [
                "id": bookId, "title": "Meditations", "author": "Marcus Aurelius", "icon": "📌",
                "category": "Productivity", "categories": ["Productivity", "Self Improvement"],
                "difficulty": "Medium", "estimatedMinutes": 144, "chapterCount": 12, "pages": 461,
                "synopsis": "A modern reading of attention, focus, habits, productivity, and self improvement with concise summaries, scenarios, quizzes, and gated chapter progression.",
                "tags": ["attention", "focus", "habits"], "variantFamily": "EMH", "publishedVersion": 3,
            ],
            [
                "id": "the-art-of-war", "title": "The Art of War", "author": "Sunzi", "icon": "⚔️",
                "category": "Productivity", "categories": ["Productivity", "Self Improvement"],
                "difficulty": "Hard", "estimatedMinutes": 156, "chapterCount": 13, "pages": 68,
                "synopsis": "A modern reading of Sun Tzu's thirteen chapters on strategy, deception, terrain, intelligence, and the conditions that produce victory before battle begins.",
                "tags": ["attention", "focus", "habits"], "variantFamily": "EMH", "publishedVersion": 4,
            ],
            [
                "id": "the-prince", "title": "The Prince", "author": "Niccolo Machiavelli", "icon": "👑",
                "category": "Classics", "categories": ["Classics", "Political Philosophy", "Leadership"],
                "difficulty": "Hard", "estimatedMinutes": 312, "chapterCount": 26, "pages": 176,
                "synopsis": "A modern reading of political founding, power, arms, fortune, reputation, and statecraft across Machiavelli's twenty-six chapters.",
                "tags": ["statecraft", "power", "political realism", "leadership", "fortune"], "variantFamily": "EMH", "publishedVersion": 2,
            ],
        ]
    }

    private static let chapterTitles = [
        "Book I — Debts and Lessons",
        "Book II — Meeting Difficult People",
        "Book III — Make Haste While Judgment Is Clear",
        "Book IV — Retreat Inward, Return to the World",
        "Book V — Rise to Your Work",
        "Book VI — The Good of the Hive",
        "Book VII — Keeping Principles Alive",
        "Book VIII — Usefulness Over Appearance",
        "Book IX — Truth Against Injustice",
        "Book X — Hold Your Character",
        "Book XI — Benevolence Over Anger",
        "Book XII — Living in the Present",
    ]

    private static let chapterMinutes = 12

    private static func chapterId(_ number: Int) -> String {
        String(format: "\(bookId)-ch%02d", number)
    }

    private static var bookDetail: [String: Any] {
        var book = books[0]
        book["chapters"] = chapterTitles.enumerated().map { index, title -> [String: Any] in
            let id = chapterId(index + 1)
            return ["id": id, "chapterId": id, "number": index + 1, "code": String(format: "CH.%02d", index + 1), "title": title, "minutes": chapterMinutes]
        }
        return book
    }

    // MARK: - The reader's progress

    private static let chapterNumber = 3
    private static let completedChapters = [1, 2]
    /// A quiz has five questions, so each score is a multiple of 20.
    private static let scores = [1: 80, 2: 100]

    private static var chapterProgress: [String: Any] {
        ["currentChapterNumber": chapterNumber, "unlockedThroughChapterNumber": chapterNumber, "completedChapters": completedChapters]
    }

    private static var bookState: [String: Any] {
        [
            "stateStatus": "started",
            "state": [
                "currentChapterId": chapterId(chapterNumber),
                "completedChapterIds": completedChapters.map(chapterId),
                "unlockedChapterIds": (completedChapters + [chapterNumber]).map(chapterId),
                "chapterScores": Dictionary(uniqueKeysWithValues: scores.map { (chapterId($0), $1) }),
                // A chapter with its quiz took two days each.
                "chapterCompletedAt": Dictionary(uniqueKeysWithValues: completedChapters.map { (chapterId($0), timestamp(daysAgo: 2 * (chapterNumber - $0))) }),
                "lastReadChapterId": chapterId(chapterNumber),
                "lastOpenedAt": timestamp(daysAgo: 0),
            ] as [String: Any],
            "applicationStates": [String: String](),
        ]
    }

    private static var progress: [String: Any] {
        let row: [String: Any] = [
            "bookId": bookId, "pinnedBookVersion": 3,
            "bestScoreByChapter": Dictionary(uniqueKeysWithValues: scores.map { (String($0), $1) }),
            "lastOpenedAt": timestamp(daysAgo: 0), "lastActiveAt": timestamp(daysAgo: 0), "updatedAt": timestamp(daysAgo: 0),
        ]
        return [
            "summary": ["booksStarted": 1, "booksCompleted": 0, "chaptersCompleted": completedChapters.count, "averageBestScore": 90, "plan": "FREE", "freeBookSlots": 2, "unlockedBooksCount": 1] as [String: Any],
            "books": [row.merging(chapterProgress) { current, _ in current }],
        ]
    }

    /// Minutes read on each of the last five days, today first.
    private static let minutesByDay = [14, 12, 16, 11, 13]

    private static var dashboard: [String: Any] {
        let readingDays = minutesByDay.enumerated().map { daysAgo, minutes -> [String: Any] in
            let time = timestamp(daysAgo: daysAgo)
            return ["userId": "uitest-user-123", "dayKey": dayKey(daysAgo: daysAgo), "totalActiveMs": minutes * 60_000, "updatedAt": time, "lastActivityAt": time]
        }
        return [
            "catalog": [String](), "entitlement": NSNull(), "profile": NSNull(), "settings": ["privacy": ["saveReadingHistory": true]],
            "progress": [["bookId": bookId]], "bookStates": [String](), "chapterStates": [String](), "saved": [String](),
            "readingDays": readingDays, "badgeAwards": [String](), "insightPointsBalance": 120,
            "readingDayTimezone": TimeZone.current.identifier, "readingDayToday": dayKey(daysAgo: 0), "todayReadingMinutes": minutesByDay[0],
            "partial": false, "warnings": [String](),
        ]
    }

    /// Five days is not one of the app's milestones, so nothing celebrates over
    /// the screen that is photographed.
    private static var streak: [String: Any] {
        [
            "currentStreak": minutesByDay.count, "longestStreak": 9, "lastActiveDate": dayKey(daysAgo: 0), "shieldsHeld": 1,
            "consistencyScore": 40, "nextMilestone": ["days": 7, "ip": 50, "daysRemaining": 2], "milestonesReached": [3],
        ]
    }

    /// The table's Free plan, with this reader's book as the unlocked one.
    private static var entitlement: [String: Any]? {
        guard let table = CFStubRoutes.response(for: "/book/me/entitlements", method: "GET") else { return nil }
        let text = String(bytes: table.body, encoding: .utf8)?.replacingOccurrences(of: "b-atomic-habits", with: bookId)
        return text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]
    }

    // MARK: - Reviews

    private struct ReviewCard {
        let chapter: Int, id: String, front: String, back: String
    }

    private static let reviewCards = [
        ReviewCard(chapter: 1, id: "rc01", front: "You admire someone who taught you restraint. What question turns that admiration into practice?", back: "The right question moves from the teacher to the student's next observable action. The practice asks what specific behavior, in the next situation that tempts excess, would prove the lesson has crossed from admiration into conduct."),
        ReviewCard(chapter: 1, id: "rc02", front: "A mentor's old method feels unfashionable, but it protected fairness. What should you check before changing it?", back: "Name the trait the method carried. If the change keeps the trait alive, revise it. If the change only helps you look original, you are trading inheritance for display."),
        ReviewCard(chapter: 1, id: "rc03", front: "Why is a gratitude ledger more demanding than a thank-you list?", back: "A thank-you list can stop at memory. A gratitude ledger names standards you now owe in conduct, such as careful reading, anti-display, correction, steadiness, or fairness."),
        ReviewCard(chapter: 1, id: "rc04", front: "You learned calm correction from a senior colleague, then face a public mistake. What is the test?", back: "Correct the mistake in the inherited manner while the room is watching. If you abandon the trait under pressure, your gratitude has not yet become discipline."),
        ReviewCard(chapter: 2, id: "rc01", front: "Before a known difficult interaction, what should you name besides the likely bad behavior?", back: "Name the cooperative act still owed. Expecting friction is useful only if it helps you preserve the action that justice, policy, care, or duty still requires."),
        ReviewCard(chapter: 2, id: "rc02", front: "A rude person appears exactly as expected. What is the first inner danger?", back: "The danger is treating their disorder as permission for your own. The ruling part loses when it turns another person's vice into a script it must follow."),
    ]

    private static var dueReviews: [String: Any] {
        let cards = reviewCards.map { card -> [String: Any] in
            [
                "cardId": "\(chapterId(card.chapter))-\(card.id)", "bookId": bookId, "chapterId": chapterId(card.chapter),
                "front": card.front, "back": card.back, "dueAt": timestamp(daysAgo: 1), "state": "review",
                "stability": 1.2, "difficulty": 5, "elapsedDays": 1, "scheduledDays": 1, "retrievability": 0.88,
                "lastReviewAt": timestamp(daysAgo: 2), "reps": 1, "lapses": 0,
            ]
        }
        return ["cards": cards, "count": cards.count, "items": cards, "nextCursor": NSNull(), "hasMore": false]
    }

    private static var reviewStats: [String: Any] {
        ["stats": ["totalCards": 10, "dueCards": reviewCards.count, "avgRetrievability": 0.93, "bookIds": [bookId]] as [String: Any]]
    }

    // MARK: - Chapter 3

    private static let deepRead = [
        "A warning sits under the whole discipline: understanding may fail before life ends. That is why the command to make haste is not a call to run faster. It is a call to stop postponing the clean use of judgment while judgment is still available.",
        "The image of ripe figs and bent grain teaches the eye to see consequence without flinching from it. Age, bruised fruit, a face changed by time: these do not become ugly simply because they show process and ending. The trained eye stops demanding polished surfaces before it can accept reality. Grace learns this in the orchard when a speckled pear cuts sweet and a glossy one cuts hard.",
        "Perception is a moral skill before it is a mood.",
        "Mathieu sees unopened bills leaning near his father's sugar bowl and wants another explanation. Stress, bad mail, a busy week. But the clinic form is on the table, and his father's clearest planning window may not stay open. He books the assessment while his father can still choose.",
        "The limit is that haste can disguise vanity. You can rush in order to look decisive, chase praise, or flee discomfort. This urgency is narrower. It asks whether delay is protecting justice, truth, temperance, and fortitude, or only protecting your mood.",
    ].joined(separator: "\n\n")

    private static let memorableLines = ["A mind can run out before the clock does.", "Perception is a moral skill before it is a mood.", "The counterfeits are easy to name after the fact."]
    private static let keyTakeaway = "Make haste by choosing judgment now: strip delay of its noble excuses, keep a few principles ready, and act before the mind trades clarity for polish, praise, or idle hope."

    /// Only the reading depth the capture opens is served.
    private static var chapter: [String: Any] {
        let content: [String: Any] = [
            "chapterBreakdown": toneKeyed(deepRead), "takeaways": memorableLines,
            "keyTakeaways": memorableLines.map { ["point": toneKeyed($0)] },
        ]
        return [
            "chapter": [
                "chapterId": chapterId(chapterNumber), "number": chapterNumber, "title": chapterTitles[chapterNumber - 1],
                "readingTimeMinutes": chapterMinutes, "activeVariant": "medium", "availableVariants": ["medium"],
                "content": content, "contentVariants": ["medium": content], "examples": [String](),
                "keyTakeawayCard": toneKeyed(keyTakeaway),
                "v21Extras": [
                    "hook": "The cursor blinks under Statement of Facts while Derek's last clear hour drains into another article.",
                    "counterintuition": "Haste is not speed, but the timely use of judgment before the faculty that still sees duty begins to blur.",
                    "tryThisNow": "Look at one delayed duty and ask what faculty may weaken if you keep postponing it, then do the first clean step.",
                    "keyTakeaway": keyTakeaway,
                    "memorableLines": memorableLines.map { ["text": $0] },
                ] as [String: Any],
            ] as [String: Any],
            "progress": chapterProgress,
        ]
    }

    // MARK: - The quiz of chapter 3

    private static let questions: [(prompt: String, choices: [String])] = [
        (
            "A designer says she needs to make haste on a stalled project. Which action best shows the kind of haste taught here?",
            ["Add three more tasks so the project feels active.",
             "Set an aggressive deadline to create pressure.",
             "Name the clear decision and make it before fatigue blurs it."]
        ),
        (
            "A documentary editor keeps three beautiful shots because removing them would force a final decision about the ending. What should she do?",
            ["Export a version with the shots and ask viewers to decide.",
             "Wait a week so the choice feels less emotional.",
             "Delete the evasive shots and export while her judgment is still clear."]
        ),
        (
            "A son notices unpaid bills, repeated payments, and a clinic form he keeps moving around the kitchen. His father can still discuss plans clearly. What fits the lesson?",
            ["Wait until the pattern is undeniable, so the appointment does not feel premature.",
             "Book the assessment while his father can still help choose the next steps.",
             "Hide the bills to reduce family stress."]
        ),
        (
            "During an case where orchard apprentice keeps choosing glossy fruit that looks perfect but cuts hard. What mental move should she practice?",
            ["Judge by the flesh and ripeness, not by the first polished surface.",
             "Reject all bruised fruit because decay signals failure.",
             "Ask customers which fruit looks most attractive."]
        ),
        (
            "In a situation where clinic student preparing a filing keeps opening background articles even though the client's facts are ready and the deadline is close. What should he do next?",
            ["Read one more source so the declaration includes enough background to feel professionally defended.",
             "Ask another student whether the research looks complete before committing the client's facts to the draft.",
             "Close the tabs and draft the client declaration while the facts are fresh."]
        ),
    ]

    /// A fresh attempt: nothing chosen, and no answer key.
    private static var quiz: [String: Any] {
        let served = questions.enumerated().map { index, question -> [String: Any] in
            let id = String(format: "q%02d", index + 1)
            let choices = question.choices.enumerated().map { ["choiceId": "\(id)::choice::\($0)", "text": $1] }
            return ["questionId": id, "prompt": question.prompt, "choices": choices, "selectedChoiceId": NSNull()]
        }
        return [
            "quiz": [
                "chapterId": chapterId(chapterNumber), "chapterNumber": chapterNumber, "title": chapterTitles[chapterNumber - 1],
                "passingScorePercent": 70, "status": "ready", "attemptNumber": 1, "nextAttemptNumber": 1, "attemptsCount": 0,
                "failureStreak": 0, "cooldownSeconds": 0, "nextAttemptAvailableAt": NSNull(), "highestScorePercent": 0,
                "unlockedNextChapter": false, "questions": served, "result": NSNull(), "history": [String](),
            ] as [String: Any],
            "progress": chapterProgress,
        ]
    }

    // MARK: - Values

    /// The server repeats one text for all three tones of these books.
    private static func toneKeyed(_ text: String) -> [String: String] {
        ["gentle": text, "direct": text, "competitive": text]
    }

    private static func day(daysAgo: Int) -> Date {
        Calendar(identifier: .gregorian).date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
    }

    private static func timestamp(daysAgo: Int) -> String {
        day(daysAgo: daysAgo).formatted(.iso8601)
    }

    /// `yyyy-MM-dd` in the device's zone, which is the zone the app sends.
    private static func dayKey(daysAgo: Int) -> String {
        day(daysAgo: daysAgo).formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }
}
// swiftlint:enable line_length
#endif
