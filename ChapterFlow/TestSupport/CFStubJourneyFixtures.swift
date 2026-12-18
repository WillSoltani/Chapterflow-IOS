#if DEBUG
import Foundation

// swiftlint:disable line_length
/// Deterministic fixture bodies for the WP-JOURNEY-01 hermetic learning journeys.
///
/// Split out of ``CFStubRoutes`` so the journey corpus can be long enough to be
/// *read* — the central-loop journeys drive the real reader, so the chapter has
/// to produce enough blocks for a position change to be a real position change
/// rather than a rounding artefact of a three-block page.
///
/// Two determinism rules hold for everything in this file:
///
/// 1. **Tone-invariant text.** Every `gentle` / `direct` / `competitive` string a
///    journey asserts on is identical, so an assertion can never depend on which
///    tone the reader's stored per-book preference resolves to.
/// 2. **No wall-clock dependence.** Review due dates are fixed points far in the
///    past, so a card is due on any machine at any hour (a fixture dated "now
///    minus an hour" expires at UTC midnight and turns green suites red).
nonisolated enum CFStubJourneyFixtures {

    // MARK: - Chapter

    /// Chapter 1 of the fixture book, sized for real scrolling.
    ///
    /// Block plan (``ReaderContentBuilder`` order): title heading, breakdown
    /// paragraph, "Key Takeaways" heading + 8 takeaway cards, "One-Minute Recap"
    /// heading + recap, activation callout, "Self-Check" heading + 3 bullets,
    /// "Reflect" heading + 3 bullets — around two dozen blocks, several screens
    /// of real scrolling. (Measured, on the reader's own scrubber: an unread
    /// chapter opens at 4 percent read, i.e. block 1 of ~25.)
    ///
    /// This size is also what exposes `READER-SCROLL-STALL`: scrolling a chapter
    /// of this length wedges the reader's main thread inside SwiftUI layout. The
    /// fixture is deliberately NOT shrunk to route around that — a fixture tuned
    /// until the app stops failing is a fixture that hides the defect.
    static let chapter: String = """
    {"chapter":{"chapterId":"ch-ah-1","number":1,"title":"The Surprising Power of Atomic Habits","readingTimeMinutes":20,"activeVariant":"medium","availableVariants":["easy","medium","hard"],"contentVariants":{"medium":{"chapterBreakdown":\(tone(breakdown)),"keyTakeaways":[\(takeaways)],"oneMinuteRecap":\(tone(recap)),"activationPrompt":\(tone(activation)),"selfCheckPrompts":[\(tone(selfCheck1)),\(tone(selfCheck2)),\(tone(selfCheck3))],"reflectionPrompts":[\(tone(reflect1)),\(tone(reflect2)),\(tone(reflect3))]}},"examples":[],"implementationPlan":null,"reviewCards":[{"cardId":"card-1","front":"What happens when you improve 1% every day for a year?","back":\(tone("You become 37 times better."))}],"keyTakeawayCard":{"cardId":"ktc-1","front":"The core insight of Atomic Habits","back":\(tone("Small habits compound into large outcomes."))},"v21Extras":null},"progress":{"progressRev":1,"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[],"bestScoreByChapter":{},"preferredVariant":"medium"}}
    """

    /// The paragraph a journey long-presses to make a durable reader note.
    /// Unique in the chapter, so the XCUITest query cannot match two elements.
    static let breakdown = "Atomic journey paragraph: small habits compound remarkably over time."

    /// The last of the eight takeaway cards — deep enough into the chapter that
    /// it is only on screen after the reader has really scrolled.
    static let lastTakeaway = "Atomic journey takeaway eight: the eighth marginal gain."

    private static let recap = "Atomic journey recap: habits compound."
    private static let activation = "Atomic journey activation: pick one habit to improve today."
    private static let selfCheck1 = "Atomic journey self-check one."
    private static let selfCheck2 = "Atomic journey self-check two."
    private static let selfCheck3 = "Atomic journey self-check three."
    private static let reflect1 = "Atomic journey reflection one."
    private static let reflect2 = "Atomic journey reflection two."
    private static let reflect3 = "Atomic journey reflection three."

    /// Eight distinct takeaway cards — enough blocks that a mid-chapter anchor is
    /// genuinely reachable at the top of the scroll view.
    private static var takeaways: String {
        let points = [
            "Atomic journey takeaway one: a 1% gain is invisible on the day it is made.",
            "Atomic journey takeaway two: the second marginal gain.",
            "Atomic journey takeaway three: the third marginal gain.",
            "Atomic journey takeaway four: the fourth marginal gain.",
            "Atomic journey takeaway five: the fifth marginal gain.",
            "Atomic journey takeaway six: the sixth marginal gain.",
            "Atomic journey takeaway seven: the seventh marginal gain.",
            lastTakeaway,
        ]
        return points.map { "{\"point\":\(tone($0))}" }.joined(separator: ",")
    }

    /// Renders one string as all three tones, so no assertion depends on which
    /// tone the reader's stored preference resolves to.
    private static func tone(_ text: String) -> String {
        "{\"gentle\":\"\(text)\",\"direct\":\"\(text)\",\"competitive\":\"\(text)\"}"
    }

    // MARK: - Private book state

    /// The account-scoped state body, matching `BookUserBookState` exactly.
    ///
    /// Every key is required by the model. The fixture this replaced omitted
    /// `chapterCompletedAt` and the whole `stateStatus` authority field, so Book
    /// Detail rendered "Reading Status Unavailable" with a DISABLED primary
    /// action — for every run of the existing suite, which never looked.
    private static let bookStateBody = """
    {"currentChapterId":"ch-ah-1","completedChapterIds":[],"unlockedChapterIds":["ch-ah-1"],"chapterScores":{},"chapterCompletedAt":{},"lastReadChapterId":"ch-ah-1","lastOpenedAt":"2026-01-01T00:00:00.000Z"}
    """

    /// `GET /book/me/books/{id}/state` — authoritative started/not-started.
    ///
    /// `CF_STUB_BOOK_NOT_STARTED=1` serves the first-use shape so a journey can
    /// exercise the real Start Reading path; the default is the started shape
    /// the resume journeys need.
    static var bookStateGet: String {
        let status = ProcessInfo.processInfo.environment["CF_STUB_BOOK_NOT_STARTED"] == "1"
            ? "not_started"
            : "started"
        return """
        {"stateStatus":"\(status)","state":\(bookStateBody),"applicationStates":{}}
        """
    }

    /// `POST /book/me/books/{id}/start` — the body the DEPLOYED route sends,
    /// `app/app/api/book/me/books/[bookId]/start/route.ts:37-51` (backend-ref
    /// `ef6f6a7ee`):
    ///
    /// ```ts
    /// const response = bookOk({
    ///   bookId,
    ///   entitlement: { plan, proStatus: ... ?? "inactive", freeBookSlots, unlockedBookIds },
    ///   progress: { pinnedBookVersion, currentChapterNumber,
    ///               unlockedThroughChapterNumber, completedChapters },
    /// });
    /// ```
    ///
    /// There is no `state` key. The fixture this replaced served
    /// `{"state":…,"applicationStates":{}}` — the shape the client wanted, not
    /// the one the server sends — so every hermetic journey passed Start Reading
    /// while every real account failed it (CR1-contract-decode-exhaustive-01).
    /// The entitlement mirrors ``CFStubRoutes`` `entitlementFree`.
    static let bookStateStart = """
    {"bookId":"b-atomic-habits","entitlement":{"plan":"FREE","proStatus":"inactive","freeBookSlots":2,"unlockedBookIds":["b-atomic-habits"]},"progress":{"pinnedBookVersion":1,"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
    """

    // MARK: - Reviews

    /// A deck of exactly two cards whose due dates are fixed points in 2020, so
    /// they are due regardless of the machine clock or the hour of the run.
    ///
    /// `stability` and `difficulty` are carried to match the deployed card shape.
    /// They are optional in `FsrsCard` under the server-evolution contract, and a
    /// card without them still decodes and grades: the app computes no schedule of
    /// its own (W3-QUIZ-REVIEW removed the client FSRS port).
    static let reviewsDeckDue = """
    {"cards":[{"cardId":"card-journey-1","bookId":"b-atomic-habits","chapterId":"ch-ah-1","front":"Journey review one: what compounds?","back":"Journey answer one: small habits compound.","dueAt":"2020-01-01T00:00:00.000Z","state":"due","stability":5.2,"difficulty":5,"elapsedDays":3,"scheduledDays":4,"retrievability":0.9,"lastReviewAt":"2019-12-28T00:00:00.000Z","reps":3,"lapses":0},{"cardId":"card-journey-2","bookId":"b-atomic-habits","chapterId":"ch-ah-1","front":"Journey review two: what is the 1% rule?","back":"Journey answer two: one percent better every day.","dueAt":"2020-01-02T00:00:00.000Z","state":"due","stability":4.1,"difficulty":6,"elapsedDays":2,"scheduledDays":3,"retrievability":0.88,"lastReviewAt":"2019-12-30T00:00:00.000Z","reps":2,"lapses":1}],"count":2}
    """

    /// The deck served to the **refused-grade** journey, with card ids of its own.
    ///
    /// The refusal journey ends by design with grades the server would not take,
    /// still journaled on the device. Sharing subjects with the accepted-grade
    /// journey would make one journey's residue decide what the other sees:
    /// `ReviewsDeck.dueCards()` withholds any card id in `pendingCardIDs` or
    /// `awaitingScheduleCardIDs`, so a leftover row for `card-journey-1` shrinks
    /// the other journey's deck and its CTA label. Distinct ids mean neither
    /// journey can withhold a card from the other, whichever runs first.
    ///
    /// (Ordering is not what makes them safe — `JourneyTestCase` resets the
    /// account's durable state at launch, so no residue crosses at all. This is
    /// the second lock: the isolation survives that seam being removed.)
    static let reviewsDeckRefused = """
    {"cards":[{"cardId":"card-journey-refused-1","bookId":"b-atomic-habits","chapterId":"ch-ah-1","front":"Journey refused review one: what did the server not take?","back":"Journey refused answer one: this grade stayed on the device.","dueAt":"2020-01-01T00:00:00.000Z","state":"due","stability":5.2,"difficulty":5,"elapsedDays":3,"scheduledDays":4,"retrievability":0.9,"lastReviewAt":"2019-12-28T00:00:00.000Z","reps":3,"lapses":0},{"cardId":"card-journey-refused-2","bookId":"b-atomic-habits","chapterId":"ch-ah-1","front":"Journey refused review two: where is the grade now?","back":"Journey refused answer two: still saved here.","dueAt":"2020-01-02T00:00:00.000Z","state":"due","stability":4.1,"difficulty":6,"elapsedDays":2,"scheduledDays":3,"retrievability":0.88,"lastReviewAt":"2019-12-30T00:00:00.000Z","reps":2,"lapses":1}],"count":2}
    """

    /// `POST /book/me/reviews/{cardId}` — the server's authoritative card back,
    /// scheduled far enough ahead that a re-read of the deck cannot re-offer it.
    ///
    /// Acceptance is what this body means, and the journeys prove they can tell:
    /// `ReviewLoopJourneyTests` requires the app to be holding no grade of its
    /// own once the deck has been worked, and `ReviewGradeRefusedJourneyTests`
    /// runs the same flow with `CF_STUB_REVIEW_GRADE_REFUSED=1` (503 on every
    /// attempt) and requires the app to say the grade is still on the device.
    /// Without that second journey this fixture would be an unchecked claim.
    static let reviewGradeAccepted = """
    {"card":{"cardId":"card-journey-1","bookId":"b-atomic-habits","chapterId":"ch-ah-1","front":"Journey review one: what compounds?","back":"Journey answer one: small habits compound.","dueAt":"2099-01-01T00:00:00.000Z","state":"due","reps":4,"lapses":0}}
    """

    // MARK: - Reading partner (V1-02 / V1-05)

    /// `GET /book/me/pairs` with one active pair whose partner turned off both
    /// `settings.privacy.publicProfile` toggles, in the V1-02 shape
    /// (`w2/be-web-legal`, merged on `wave-backend-integration`):
    /// `me/pairs/route.ts` returns `{pair, partner}` from
    /// `_lib/pair-repo.ts` `getActivePairWithPartner`. `pair` is the stored
    /// `PAIR#ACTIVE` row (`_lib/pair-write-core.ts` `buildActivePairItem`);
    /// `partner` is `_lib/pair-partner-core.ts` `buildPairPartnerSummary`, where a
    /// hidden figure is `null` with its flag `false`, and `lastActiveDate`
    /// follows `showStreak`. `ProfileSocialJourneyTests` requires the partner
    /// views to say "Hidden by your partner" for it.
    static let pairsPartnerHidden = """
    {"pair":{"PK":"BOOKUSER#uitest-user-123","SK":"PAIR#ACTIVE","entity":"BOOK_USER_PAIR","userId":"uitest-user-123","partnerId":"uitest-partner-456","pairedAt":"2026-09-01T10:00:00.000Z","status":"active","createdAt":"2026-09-01T10:00:00.000Z","updatedAt":"2026-09-01T10:00:00.000Z"},"partner":{"displayName":"Sam Rivera","currentStreak":null,"booksInProgress":null,"lastActiveDate":null,"visibility":{"showStreak":false,"showBooksFinished":false}}}
    """

    // MARK: - Reader loop world (W3-READER-LOOP, `CF_STUB_READER_LOOP=1`)

    /// The opt-in env var for the reader-loop journeys (`ReaderLoopJourneyTests`).
    static let readerLoopKey = "CF_STUB_READER_LOOP"

    /// The reader-loop world, by exact path (so `/chapters/2` never answers
    /// `/chapters/2/quiz`): a reader who has passed chapter 1. Chapter 1 and 2 both
    /// carry the progress `buildProgressAfterQuizPass` leaves
    /// (`_lib/quiz-session.ts:297-327`: current and unlocked-through 2, chapter 1
    /// completed), and `GET /book/me/progress` serves it in the deployed shape.
    static func readerLoopBody(for path: String) -> String? {
        switch path {
        case "/book/books/b-atomic-habits/chapters/1": chapterOnePassed
        case "/book/books/b-atomic-habits/chapters/2": chapterTwo
        case "/book/me/progress": progressAfterPass
        default: nil
        }
    }

    /// Chapter 1's body with the post-pass progress envelope. Derived from
    /// ``chapter`` so the content is the one every other journey reads; if that
    /// envelope ever changes, this replaces nothing and Next stays locked, which
    /// the journey reports.
    static let chapterOnePassed: String = chapter.replacingOccurrences(
        of: #""progress":{"progressRev":1,"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[],"bestScoreByChapter":{},"preferredVariant":"medium"}"#,
        with: #""progress":{"currentChapterNumber":2,"unlockedThroughChapterNumber":2,"completedChapters":[1]}"#
    )

    /// The title the manifest gives chapter 2 (``CFStubRoutes`` `bookManifest`).
    static let chapterTwoTitle = "How Habits Shape Your Identity"

    /// `GET /book/books/{bookId}/chapters/2` in the DEPLOYED shape:
    /// `books/[bookId]/chapters/[chapterNumber]/route.ts:59-83` (backend-ref
    /// `ef6f6a7ee`) sends `content` (the active variant) beside `contentVariants`,
    /// and a `progress` projected to exactly `currentChapterNumber`,
    /// `unlockedThroughChapterNumber` and `completedChapters`.
    static var chapterTwo: String {
        let medium = """
        {"chapterBreakdown":\(tone(identityBreakdown)),"keyTakeaways":[{"point":\(tone("Identity journey takeaway one: behaviour follows identity."))},{"point":\(tone("Identity journey takeaway two: every action is a vote."))}],"oneMinuteRecap":\(tone("Identity journey recap: decide who you are.")),"activationPrompt":\(tone("Identity journey activation: name the person you want to be.")),"selfCheckPrompts":[\(tone("Identity journey self-check one."))],"reflectionPrompts":[\(tone("Identity journey reflection one."))]}
        """
        return """
        {"chapter":{"chapterId":"ch-ah-2","number":2,"title":"\(chapterTwoTitle)","readingTimeMinutes":18,"activeVariant":"medium","availableVariants":["easy","medium","hard"],"content":\(medium),"contentVariants":{"medium":\(medium)},"examples":[],"implementationPlan":null,"reviewCards":[],"keyTakeawayCard":null,"v21Extras":null},"progress":{"currentChapterNumber":2,"unlockedThroughChapterNumber":2,"completedChapters":[1]}}
        """
    }

    /// Chapter 2's opening paragraph — in no other fixture.
    static let identityBreakdown = "Identity journey paragraph: lasting change starts with who you believe you are."

    /// `GET /book/me/progress` in the DEPLOYED shape, `me/progress/route.ts:40-53`
    /// (`summary` from `_lib/progress-repo.ts:458` `summarizeProgress`).
    static let progressAfterPass = """
    {"summary":{"booksStarted":1,"booksCompleted":0,"chaptersCompleted":1,"averageBestScore":100,"plan":"FREE","freeBookSlots":2,"unlockedBooksCount":1},"books":[{"bookId":"b-atomic-habits","pinnedBookVersion":3,"currentChapterNumber":2,"unlockedThroughChapterNumber":2,"completedChapters":[1],"bestScoreByChapter":{"1":100},"lastOpenedAt":"2026-10-01T12:00:00.000Z","lastActiveAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z"}]}
    """

    // MARK: - Social surfaces world (carried from W2-SOCIAL-SURFACES, `CF_STUB_SOCIAL_SURFACES=1`)

    /// The opt-in env var for `SocialSurfacesJourneyTests` (invariants 35-36).
    static let socialSurfacesKey = "CF_STUB_SOCIAL_SURFACES"

    /// The partner of the one active pair, and the profile it opens.
    static let socialPartnerId = "uitest-partner-789"
    static let socialPartnerName = "Riley Chen"

    /// `GET /book/me/pairs` with one active pair whose partner shares both
    /// figures, in the V1-02 shape ``pairsPartnerHidden`` documents
    /// (`{pair, partner}`, `_lib/pair-partner-core.ts` `buildPairPartnerSummary`).
    static let pairsSocialSurfaces = """
    {"pair":{"PK":"BOOKUSER#uitest-user-123","SK":"PAIR#ACTIVE","entity":"BOOK_USER_PAIR","userId":"uitest-user-123","partnerId":"\(socialPartnerId)","pairedAt":"2026-09-01T10:00:00.000Z","status":"active","createdAt":"2026-09-01T10:00:00.000Z","updatedAt":"2026-09-01T10:00:00.000Z"},"partner":{"displayName":"\(socialPartnerName)","currentStreak":5,"booksInProgress":2,"lastActiveDate":"2026-09-30","visibility":{"showStreak":true,"showBooksFinished":true}}}
    """

    /// `GET /book/users/{userId}/profile` 200, the W1-BE-PROFILE-PREFS shape
    /// (`PLAN/state/waves/packages/W1-BE-PROFILE-PREFS.md`, "Contracts";
    /// backend branch `w1/be-profile-prefs`, not deployed until W8), with a
    /// non-null `displayName`. `badgeCount` is a figure only the profile shows.
    static let partnerPublicProfile = """
    {"profile":{"userId":"\(socialPartnerId)","displayName":"\(socialPartnerName)","avatarUrl":null,"avatarEmoji":null,"tier":"analyst","currentStreak":5,"booksFinished":2,"equippedFrame":null,"equippedTheme":null,"badgeCount":3,"joinedAt":"2026-01-01T00:00:00.000Z"}}
    """

    /// The one example the reflections part offers a composer for.
    static let socialExampleId = "ex-journey-cue"
    static let socialExampleTitle = "Journey example: the morning cue"

    /// Chapter 1 with one example that carries an `exampleId` (the shared
    /// ``chapter`` has `"examples":[]`). Same content otherwise.
    static let chapterWithExamples: String = chapter.replacingOccurrences(
        of: #""examples":[]"#,
        with: #""examples":[{"exampleId":"\#(socialExampleId)","title":"\#(socialExampleTitle)","scenario":\#(tone("Journey example scenario: the book waits on the pillow every morning.")),"whatToDo":["Put the book where the day starts."],"whyItMatters":\#(tone("An obvious cue lets the habit start itself.")),"contexts":["personal"],"category":"personal"}]"#
    )

    /// What the reflect journey types. The stub cannot read a request body
    /// (`CFStubRoutes.response(for:method:)` takes none), so the read-back serves
    /// exactly this text, and the journey types exactly this text.
    static let socialReflectionText = "Journey reflection: I read one page with my morning coffee."

    /// One stored reflection, the W1-BE-NOTEBOOK `reflections.get` item shape
    /// (`PLAN/state/waves/packages/W1-BE-NOTEBOOK.md`, as quoted in
    /// W2-SOCIAL-SURFACES.md "Contracts"; backend branch `w1/be-notebook`).
    private static func storedReflection(chapter: Int) -> String {
        #"{"reflectionId":"b-atomic-habits:\#(chapter):\#(socialExampleId)","bookId":"b-atomic-habits","chapterN":\#(chapter),"exampleId":"\#(socialExampleId)","text":"\#(socialReflectionText)","createdAt":"2026-10-01T12:00:00.000Z","updatedAt":"2026-10-01T12:00:00.000Z","feedbackText":null}"#
    }

    /// `POST /book/me/reflections/{bookId}/{n}`: the deployed keys
    /// (`me/reflections/[bookId]/[chapterNumber]/route.ts:136-142`; `amount` is
    /// `INSIGHT_POINTS_AMOUNTS.reflectionSubmitted`, 5) plus W1-BE-NOTEBOOK's
    /// `reflection`, the stored item.
    static func reflectionPosted(chapter: Int) -> String {
        #"{"awarded":true,"amount":5,"alreadyClaimed":false,"reason":null,"balance":125,"reflection":"# + storedReflection(chapter: chapter) + "}"
    }

    /// `GET /book/me/reflections/{bookId}/{n}` once this launch's `POST` was answered.
    static func reflectionsAfterSave(chapter: Int) -> String {
        #"{"reflections":["# + storedReflection(chapter: chapter) + "]}"
    }

    /// `POST /book/me/reflections/b-atomic-habits/1/feedback` (W5-REFLECT-CAPTURE,
    /// V2-14): `200 text/event-stream`, framed by the deployed route's own writer
    /// (`ef6f6a7ee` `me/reflections/[bookId]/[chapterNumber]/feedback/route.ts`):
    /// one `data: {"type":"token","text":…}` per chunk (`:165`), then
    /// `data: {"type":"done","fullText":…,"cached":false}` (`:171`), each ending
    /// `\n\n`, keys in `JSON.stringify` order, headers `:230-236`. One chunk, as
    /// a buffering proxy delivers it. `nil` for any other request; the stub reads
    /// no body, so it answers for the one reflection the journey saved.
    static func reflectionFeedbackStream(for path: String, method: String) -> String? {
        guard method == "POST", path == "/book/me/reflections/b-atomic-habits/1/feedback" else { return nil }
        return reflectionFeedbackTokens.map { #"data: {"type":"token","text":"\#($0)"}"# + "\n\n" }.joined()
            + #"data: {"type":"done","fullText":"\#(reflectionFeedbackText)","cached":false}"# + "\n\n"
    }

    /// The feedback the journey reads back, in the route's chunks; `done`'s
    /// `fullText` is their concatenation (`route.ts:162`).
    static let reflectionFeedbackTokens = ["Coffee is a cue ", "you already keep, ", "so one page rides ", "on it every morning."]
    static var reflectionFeedbackText: String { reflectionFeedbackTokens.joined() }
}

// MARK: - W2-SURFACES engagement bodies

/// Moved here unchanged from `CFStubRoutes.swift` (W3-READER-LOOP) so that file
/// stays under swiftlint's 600-line limit; the route rows still name them.
nonisolated extension CFStubRoutes {
    /// `GET /book/me/shop` — `me/shop/route.ts:57-94` (`type` from `personalization-catalog.ts:6`).
    static let engagementShop = #"{"items":[{"id":"obsidian","name":"Obsidian","description":"Pure black tones with subtle geometric patterns.","type":"theme","ipCost":400,"tierGate":null,"meetsTierGate":true,"affordable":false},{"id":"frame-analyst","name":"Analyst Frame","description":"A frame for analysts.","type":"frame","ipCost":150,"tierGate":"analyst","meetsTierGate":false,"affordable":false}],"giftAFriend":{"id":"gift_friend_pro_week","name":"Gift a Friend 1 Week Pro","description":"Give a friend a free week of Pro access.","ipCost":800,"repeatable":true,"availableToAll":true,"affordable":false},"balance":120,"currentTier":"reader"}"#

    static let engagementJourneyDefinition = ##""journeyId":"j-habits","title":"Habits That Stick","description":"Build habits that last.","category":"productivity","difficulty":"beginner","estimatedWeeks":4,"badge":{"badgeId":"journey-habits","name":"Habit Architect","icon":"repeat"},"bonusIP":300,"coverGradient":["#2D6A4F","#1B4332"]"##

    /// `GET /book/books/journeys` — `books/journeys/route.ts:13-27` (definitions, no `progress` until started).
    static var engagementJourneys: String {
        #"{"journeys":[{"# + engagementJourneyDefinition + #","books":[{"bookId":"b-atomic-habits","order":1,"reason":"Start with the system."}]}]}"#
    }

    /// `GET /book/me/journeys/{id}` — `me/journeys/[journeyId]/route.ts:15-61`; not started, so no `progress`.
    static var engagementJourneyDetail: String {
        #"{"journey":{"# + engagementJourneyDefinition + #","books":[{"bookId":"b-atomic-habits","order":1,"reason":"Start with the system.","title":"Atomic Habits","author":"James Clear","coverImage":null,"category":"Productivity","completed":false}]}}"#
    }

    /// `POST /book/me/journeys/{id}/start` — `start/route.ts:39-40`: the flat progress item.
    static let engagementJourneyStart = #"{"journey":{"userId":"uitest-user-123","journeyId":"j-habits","startedAt":"2026-09-26T12:00:00.000Z","currentBookIndex":0,"completedBookIds":[],"completedAt":null,"createdAt":"2026-09-26T12:00:00.000Z","updatedAt":"2026-09-26T12:00:00.000Z"},"started":true}"#

    /// `GET /book/events/active` — `events/active/route.ts:16-43`, `_lib/types.ts:1059-1070`; not joined.
    static let engagementActiveEvent = #"{"events":[{"eventId":"autumn-sprint","title":"Autumn Sprint","description":"Read ten chapters before the leaves fall.","startDate":"2026-09-15T00:00:00.000Z","endDate":"2099-10-15T00:00:00.000Z","books":["b-atomic-habits"],"dailyChapterTarget":2,"targetChapters":10,"badge":{"badgeId":"event-autumn","name":"Autumn Reader","icon":"leaf"},"bonusIP":200}]}"#

    static let engagementParticipation = #"{"userId":"uitest-user-123","eventId":"autumn-sprint","joinedAt":"2026-09-26T12:00:00.000Z","dailyProgress":{},"totalChaptersCompleted":0,"completed":false,"completedAt":null,"badgeAwarded":false,"ipBonusAwarded":false,"createdAt":"2026-09-26T12:00:00.000Z","updatedAt":"2026-09-26T12:00:00.000Z"}"#

    /// `POST /book/me/events/{id}/join` — `join/route.ts:13-42` (`types.ts:1079-1091`).
    static var engagementEventJoin: String { #"{"participation":"# + engagementParticipation + #","isNew":true}"# }

    /// `GET /book/me/events/{id}/progress` — `progress/route.ts:12-25`.
    static var engagementEventProgress: String { #"{"progress":"# + engagementParticipation + "}" }

    static let engagementCommitment = #"{"userId":"uitest-user-123","commitmentId":"c-ah-2","bookId":"b-atomic-habits","chapterNumber":2,"ifThenPlan":"If I pour my coffee, then I read one page.","commitDate":"2026-09-25T12:00:00.000Z","followUpDate":"2099-09-28T12:00:00.000Z","followUpDays":3,"status":"active","followThroughReflection":null,"followThroughSubmittedAt":null,"ipAwarded":0,"notificationSentAt":null,"createdAt":"2026-09-25T12:00:00.000Z","updatedAt":"2026-09-25T12:00:00.000Z"}"#

    /// `GET /book/me/commitments` — `me/commitments/route.ts:83-97` (`_lib/types.ts:821-838`): one, for chapter 2.
    static var engagementCommitments: String { #"{"commitments":["# + engagementCommitment + "]}" }

    /// `POST /book/me/commitments` — `route.ts:79`.
    static var engagementCommitmentCreated: String { #"{"commitment":"# + engagementCommitment + #","created":true}"# }

    /// `GET /book/me/books/{id}/chapters/{n}/scenarios` — `scenarios/route.ts:121-146`.
    static let engagementScenarios = #"{"approvedScenarios":[{"id":"community-sub-7","title":"Two-minute start","scope":"work","scenario":"Before opening email I set a two-minute timer and start the report.","whatToDo":"Start the hardest task for two minutes.","whyItMatters":"Starting is the habit; the rest follows."}],"mySubmissions":[{"submissionId":"sub-1","title":"Shoes by the door","scenario":"I leave my running shoes by the door every night so the morning run starts itself.","whatToDo":"Make the cue obvious the night before.","whyItMatters":"Environment beats motivation.","scope":"personal","status":"approved","createdAt":"2026-09-20T10:00:00.000Z","reviewedAt":"2026-09-20T10:05:00.000Z"}],"points":120}"#

    /// `POST /book/moderation/reports` — W0-BE-MODERATION `moderation/reports/route.ts:20-30` (201 there).
    static let engagementReportReceived = #"{"reportId":"r-stub-1","status":"received"}"#
}
// swiftlint:enable line_length
#endif
