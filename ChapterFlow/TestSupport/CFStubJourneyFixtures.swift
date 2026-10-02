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
    /// `stability` and `difficulty` are carried deliberately. They are optional
    /// in `FsrsCard` under the server-evolution contract, but grading a card
    /// without them crashes the app in `FSRSScheduler.nextInterval` — see the
    /// finding filed with this package. This fixture therefore exercises the
    /// review loop rather than that crash, which needs its own owner.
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
}
// swiftlint:enable line_length
#endif
