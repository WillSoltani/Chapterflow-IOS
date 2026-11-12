import Foundation
import Testing
@testable import Models

// CR2-persistence-schema-and-data-actors-05 (invariants 32-35) and H4, H6 (invariant 46).
//
// A load-bearing field that goes missing or arrives mistyped either fails the
// decode (when every deployed response path sends it) or decodes as `nil` that a
// screen renders as unknown — never a plausible 0, `[]` or `""`. The full
// classification of the inventory is in the W5-SYNC-RESILIENCE report; the rows
// below are the sites this package changed.

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder.chapterFlow.decode(T.self, from: Data(json.utf8))
}

/// W2-BE-READING-DAY's `dashboard.get` body, copied from the owning branch
/// (backend `f6c776d`, `_contracts/native-contract-registry.ts:3400-3420, :3770-3792`;
/// route `me/dashboard/route.ts:155-184`), with `extra` spliced into the object.
private func zoneBucketedBody(today: String = #""todayReadingMinutes":12"#, zone: String = #""readingDayTimezone":"America/Toronto""#) -> String {
    """
    {"catalog":[],"entitlement":{"plan":"FREE"},"profile":null,"settings":{"privacy":{"saveReadingHistory":true}},\
    "progress":[],"bookStates":[],"chapterStates":[],"saved":[],"readingDays":[\
    {"userId":"user-synthetic","dayKey":"2026-09-26","totalActiveMs":720000,"updatedAt":"2026-09-27T02:30:00.000Z",\
    "lastActivityAt":"2026-09-27T02:30:00.000Z","timezone":"America/Toronto"}],"badgeAwards":[],"insightPointsBalance":140,\
    \(zone),"readingDayToday":"2026-09-26",\(today),"partial":false,"warnings":[]}
    """
}

/// The deployed aggregate before the W8 deploy (`ef6f6a7ee`, `me/dashboard/route.ts:131-148`):
/// none of the reading-day fields.
private let predeployBody = """
{"catalog":[],"entitlement":{"plan":"FREE"},"profile":null,"settings":{"privacy":{"saveReadingHistory":true}},\
"progress":[],"bookStates":[],"chapterStates":[],"saved":[],"readingDays":[],"badgeAwards":[],"insightPointsBalance":140,\
"partial":false,"warnings":[]}
"""

@Suite("Reading-day decode (H6)")
struct ReadingDayDecodeTests {

    @Test("todayReadingMinutes: a number is confirmed, null is unknown, absent is 'not zone-bucketed yet'")
    func todayMinutesNullIsUnknownAndAbsentIsNotZoneBucketed() throws {
        let confirmed = try decode(DashboardResponse.self, zoneBucketedBody()).dashboard
        #expect(confirmed.todayReadingMinutes == 12)
        #expect(confirmed.readingDayTimezone == "America/Toronto")
        #expect(confirmed.readingDayToday == "2026-09-26")
        #expect(confirmed.isZoneBucketed)

        let unknown = try decode(DashboardResponse.self, zoneBucketedBody(today: #""todayReadingMinutes":null"#)).dashboard
        #expect(unknown.todayReadingMinutes == nil)
        // Null minutes never make a body look pre-deploy: the zone says it is bucketed.
        #expect(unknown.isZoneBucketed)

        let predeploy = try decode(DashboardResponse.self, predeployBody).dashboard
        #expect(predeploy.todayReadingMinutes == nil)
        #expect(predeploy.readingDayTimezone == nil)
        #expect(predeploy.readingDayToday == nil)
        #expect(!predeploy.isZoneBucketed)
    }

    @Test("the account's disk cache keeps the reader-day fields")
    func cachedDashboardRoundTrips() throws {
        let dashboard = try decode(DashboardResponse.self, zoneBucketedBody()).dashboard
        let cached = try JSONEncoder().encode(DashboardResponse(dashboard: dashboard))
        let restored = try JSONDecoder.chapterFlow.decode(DashboardResponse.self, from: cached).dashboard
        #expect(restored.todayReadingMinutes == 12)
        #expect(restored.readingDayTimezone == "America/Toronto")
        #expect(restored.readingDayToday == "2026-09-26")
    }
}

/// The deployed streak body (`me/streak/route.ts:29-43` @ ef6f6a7ee), flat, with
/// one field replaced by `field`.
private func streakBody(replacing key: String? = nil, with field: String = "") -> String {
    var fields = [
        "currentStreak": #""currentStreak":4"#,
        "longestStreak": #""longestStreak":9"#,
        "shieldsHeld": #""shieldsHeld":2"#,
    ]
    if let key { fields[key] = field }
    return "{" + [fields["currentStreak"]!, fields["longestStreak"]!, #""lastActiveDate":"2026-07-10""#,
                  fields["shieldsHeld"]!, #""consistencyScore":47,"nextMilestone":null,"milestonesReached":[3]"#]
        .filter { !$0.isEmpty }.joined(separator: ",") + "}"
}

/// The deployed quiz submit envelope (`me/quiz/[bookId]/[chapterNumber]/submit/route.ts:268-287`,
/// `_lib/quiz-session.ts:440-455` @ ef6f6a7ee), with `cooldown` and `unlock` spliced in.
private func quizEnvelope(cooldown: String = #""cooldownSeconds":0"#, unlock: String = #""unlockedNextChapter":true"#) -> String {
    """
    {"quiz":{"chapterId":"ch01","chapterNumber":1,"title":"T","passingScorePercent":80,"status":"passed",    "attemptNumber":1,"nextAttemptNumber":null,"attemptsCount":1,"failureStreak":0,\(cooldown),    "nextAttemptAvailableAt":null,"highestScorePercent":100,\(unlock),"questions":[],    "result":{"attemptNumber":1,"scorePercent":100,"correctAnswers":2,"totalQuestions":2,"passed":true},"history":[]}}
    """
}

/// The canonical flat attempt the client's own encoder writes, with one field replaced.
private func flatAttempt(replacing key: String? = nil, with field: String = "") -> String {
    let keys = ["passed", "scorePercent", "correctCount", "totalQuestions", "cooldownSeconds", "unlockedNextChapter"]
    let values = [#""passed":true"#, #""scorePercent":100"#, #""correctCount":2"#, #""totalQuestions":2"#,
                  #""cooldownSeconds":0"#, #""unlockedNextChapter":true"#]
    let fields = zip(keys, values).map { $0 == key ? field : $1 }.filter { !$0.isEmpty }
    return "{" + (fields + [#""questionResults":[]"#]).joined(separator: ",") + "}"
}

private func streakRow(_ field: String, wire: String, read: @escaping @Sendable (StreakState) -> Int) -> LoadBearingRow {
    LoadBearingRow(
        field: "StreakState.\(field)",
        missing: streakBody(replacing: wire),
        mistyped: streakBody(replacing: wire, with: "\"\(wire)\":\"4\""),
        read: { json in (try? decode(StreakResponse.self, json)).map { String(read($0.streak)) } }
    )
}

private func flatQuizRow(_ key: String, mistyped: String) -> LoadBearingRow {
    LoadBearingRow(
        field: "QuizAttemptResult.\(key) (flat)",
        missing: flatAttempt(replacing: key),
        mistyped: flatAttempt(replacing: key, with: mistyped),
        read: { json in (try? decode(QuizAttemptResult.self, json)).map { String(describing: $0) } }
    )
}

/// One classified load-bearing field this package changed: a deployed-shape body
/// with the field removed, and one with it mistyped.
struct LoadBearingRow: Sendable, CustomTestStringConvertible {
    let field: String
    let missing: String
    let mistyped: String
    /// `nil` when the decode failed; otherwise the decoded field rendered for
    /// comparison, where `"nil"` is unknown.
    let read: @Sendable (String) -> String?

    var testDescription: String { field }
}

@Suite("Load-bearing decode (CR2-…-05)")
struct LoadBearingDecodeTests {

    static let rows: [LoadBearingRow] = [
        LoadBearingRow(
            field: "Dashboard.todayReadingMinutes",
            missing: zoneBucketedBody(today: #""unrelated":1"#),
            mistyped: zoneBucketedBody(today: #""todayReadingMinutes":"12""#),
            read: { json in
                (try? decode(DashboardResponse.self, json)).map { String(describing: $0.dashboard.todayReadingMinutes) }
            }
        ),
        LoadBearingRow(
            field: "Dashboard.readingDayTimezone",
            missing: zoneBucketedBody(zone: #""unrelated":1"#),
            mistyped: zoneBucketedBody(zone: #""readingDayTimezone":42"#),
            read: { json in
                (try? decode(DashboardResponse.self, json)).map { String(describing: $0.dashboard.readingDayTimezone) }
            }
        ),
        LoadBearingRow(
            field: "ProgressOverviewResponse.books",
            missing: #"{"summary":{"booksStarted":1}}"#,
            mistyped: #"{"summary":{"booksStarted":1},"books":"none"}"#,
            read: { json in
                (try? decode(ProgressOverviewResponse.self, json)).map { String($0.progress.count) }
            }
        ),
        streakRow("currentStreak", wire: "currentStreak") { $0.currentStreak },
        streakRow("longestStreak", wire: "longestStreak") { $0.longestStreak },
        streakRow("streakShieldsHeld", wire: "shieldsHeld") { $0.streakShieldsHeld },
        LoadBearingRow(
            field: "QuizAttemptResult.cooldownSeconds (envelope)",
            missing: quizEnvelope(cooldown: #""unrelated":1"#),
            mistyped: quizEnvelope(cooldown: #""cooldownSeconds":"0""#),
            read: { json in (try? decode(QuizAttemptResult.self, json)).map { String($0.cooldownSeconds) } }
        ),
        LoadBearingRow(
            field: "QuizAttemptResult.unlockedNextChapter (envelope)",
            missing: quizEnvelope(unlock: #""unrelated":1"#),
            mistyped: quizEnvelope(unlock: #""unlockedNextChapter":"yes""#),
            read: { json in (try? decode(QuizAttemptResult.self, json)).map { String($0.unlockedNextChapter) } }
        ),
        flatQuizRow("passed", mistyped: #""passed":"true""#),
        flatQuizRow("scorePercent", mistyped: #""scorePercent":"100""#),
        flatQuizRow("correctCount", mistyped: #""correctCount":"2""#),
        flatQuizRow("totalQuestions", mistyped: #""totalQuestions":"2""#),
        flatQuizRow("cooldownSeconds", mistyped: #""cooldownSeconds":"0""#),
        flatQuizRow("unlockedNextChapter", mistyped: #""unlockedNextChapter":"yes""#),
    ]

    /// The bodies the rows cut from decode whole, so a row that fails does so
    /// because of its one field, never because the body was broken already.
    @Test("each row's complete deployed or canonical body decodes with the measured values")
    func completeBodiesDecode() throws {
        let streak = try decode(StreakResponse.self, streakBody()).streak
        #expect((streak.currentStreak, streak.longestStreak, streak.streakShieldsHeld) == (4, 9, 2))
        let envelope = try decode(QuizAttemptResult.self, quizEnvelope())
        #expect(envelope.cooldownSeconds == 0)
        #expect(envelope.unlockedNextChapter)
        #expect(envelope.passed)
        let flat = try decode(QuizAttemptResult.self, flatAttempt())
        #expect((flat.passed, flat.scorePercent, flat.correctCount, flat.totalQuestions) == (true, 100, 2, 2))
        #expect(flat.cooldownSeconds == 0)
        #expect(flat.unlockedNextChapter)
        // The client's own cache round-trips: it always writes every field.
        let cached = try JSONEncoder().encode(flat)
        #expect(try JSONDecoder.chapterFlow.decode(QuizAttemptResult.self, from: cached).scorePercent == 100)
        let cachedStreak = try JSONEncoder().encode(StreakResponse(streak: streak))
        #expect(try JSONDecoder.chapterFlow.decode(StreakResponse.self, from: cachedStreak).streak.longestStreak == 9)
    }

    @Test("a missing or mistyped load-bearing field fails the decode or reads as unknown, never 0, [] or \"\"", arguments: rows)
    func missingOrMistypedFieldIsNeverAPlausibleValue(row: LoadBearingRow) {
        for json in [row.missing, row.mistyped] {
            let read = row.read(json)
            #expect(read == nil || read == "nil", "\(row.field) read as \(read ?? "a failed decode")")
        }
    }

    @Test("ProgressOverviewResponse with neither progress nor books does not decode as []")
    func progressOverviewWithNeitherKeyIsNotEmpty() {
        #expect(throws: DecodingError.self) {
            try decode(ProgressOverviewResponse.self, #"{"summary":{"booksStarted":0}}"#)
        }
        // The deployed shape with no books is a real empty list.
        #expect((try? decode(ProgressOverviewResponse.self, #"{"summary":{},"books":[]}"#))?.progress.isEmpty == true)
    }
}

// MARK: - V5-01 (W6-WIRE-SAFETY): the carried decode sites

// One row per site of the wave-5 decode inventory that still read a missing or
// mistyped field as 0, [], "", false or 1. Each `present` body decodes to a
// value (the control below); `missing` drops the one field and `mistyped`
// gives it the wrong JSON type. A row passes when the decode fails or the field
// reads as an explicit unknown ("nil"). Route evidence (backend f6c776d) is
// quoted at each decoder.

private let chapterSparse = #""chapterId":"c1","contentVariants":{"easy":{"importantSummary":"s"}}"#
private let flatQuizV5 = #""passed":true,"scorePercent":100,"correctCount":1,"totalQuestions":1,"cooldownSeconds":0,"unlockedNextChapter":true"#
private func quizSession(_ questions: String) -> String {
    #"{"quiz":{"chapterId":"ch01","chapterNumber":1,"status":"passed","cooldownSeconds":0,"unlockedNextChapter":true,"result":{"passed":true,"scorePercent":100,"correctAnswers":1,"totalQuestions":1}"#
        + (questions.isEmpty ? "" : "," + questions) + "}}"
}
private let aggregateBase = #""catalog":[],"entitlement":{"plan":"FREE"},"profile":null,"settings":{"privacy":{"saveReadingHistory":true}},"bookStates":[],"chapterStates":[],"saved":[],"readingDays":[],"badgeAwards":[],"partial":false,"warnings":[]"#

/// The total a progress row carries after a cache round trip: absent must stay
/// absent, never come back as a measured-looking `"totalChapters":0`.
private func progressTotalAfterRoundTrip(_ json: String) -> String? {
    guard let item = (try? decode(ProgressOverviewResponse.self, json))?.progress.first,
          let encoded = try? JSONEncoder().encode(item),
          let object = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    else { return nil }
    if item.knownTotalChapters == nil, object["totalChapters"] == nil { return "nil" }
    return String(describing: object["totalChapters"] ?? item.knownTotalChapters as Any)
}

/// The chapter count a canonical search-index book carries after a cache round
/// trip: an unknown list must stay absent, never come back as `"chapters":[]`.
private func searchChaptersAfterRoundTrip(_ json: String) -> String? {
    guard let book = (try? decode(SearchIndexResponse.self, json))?.books.first,
          let encoded = try? JSONEncoder().encode(book),
          let object = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    else { return nil }
    guard let chapters = object["chapters"] as? [Any] else { return "nil" }
    return String(chapters.count)
}

/// One V5-01 site: its deployed or canonical body, then that body with the field
/// removed and with it mistyped.
struct CarriedDecodeRow: Sendable, CustomTestStringConvertible {
    let site: String
    let present: String
    let missing: String
    let mistyped: String
    /// `nil` when the decode failed; otherwise the field, where `"nil"` is unknown.
    let read: @Sendable (String) -> String?
    var testDescription: String { site }
}

private func carried(
    _ site: String, _ present: String, _ missing: String, _ mistyped: String,
    _ read: @escaping @Sendable (String) -> String?
) -> CarriedDecodeRow {
    CarriedDecodeRow(site: site, present: present, missing: missing, mistyped: mistyped, read: read)
}

@Suite("Load-bearing decode (V5-01, carried sites)")
struct CarriedLoadBearingDecodeTests {

    static let rows: [CarriedDecodeRow] = [
        carried("#1 DepthRecommendation.confidence",
                #"{"recommendedDepth":"medium","confidence":0.8}"#,
                #"{"recommendedDepth":"medium"}"#,
                #"{"recommendedDepth":"medium","confidence":"high"}"#) { json in
            (try? decode(DepthRecommendation.self, json)).map { String(describing: $0.confidence) } },
        carried("#2 BookProgress.completedChapters",
                #"{"currentChapterNumber":2,"unlockedThroughChapterNumber":2,"completedChapters":[1]}"#,
                #"{"currentChapterNumber":2,"unlockedThroughChapterNumber":2}"#,
                #"{"currentChapterNumber":2,"unlockedThroughChapterNumber":2,"completedChapters":"1"}"#) { json in
            (try? decode(BookProgress.self, json)).map { String(describing: $0.completedChapters) } },
        carried("#10 BookManifest.chapters",
                #"{"book":{"bookId":"b1","title":"T","chapters":[{"chapterId":"c1","number":1,"title":"t"}]}}"#,
                #"{"book":{"bookId":"b1","title":"T"}}"#,
                #"{"book":{"bookId":"b1","title":"T","chapters":"none"}}"#) { json in
            (try? decode(BookManifest.self, json)).map { String(describing: $0.chapters.map(\.chapterId)) } },
        carried("#11 BookManifestChapter.number",
                #"{"id":"c1","chapterId":"c1","number":1,"code":"01","title":"t","minutes":4}"#,
                #"{"id":"c1","chapterId":"c1","code":"01","title":"t","minutes":4}"#,
                #"{"id":"c1","chapterId":"c1","number":"1","code":"01","title":"t","minutes":4}"#) { json in
            (try? decode(BookManifestChapter.self, json)).map { String(describing: $0.number) } },
        carried("#18 QuizAttemptResult session questions",
                quizSession(#""questions":[{"questionId":"q1","selectedChoiceId":"a","correctChoiceId":"a","isCorrect":true}]"#),
                quizSession(""),
                quizSession(#""questions":"none""#)) { json in
            (try? decode(QuizAttemptResult.self, json)).map { String(describing: $0.questionResults.map(\.questionId)) } },
        carried("#27 QuizAttemptResult flat questionResults",
                "{" + flatQuizV5 + #","questionResults":[{"questionId":"q1","correctChoiceId":"a","isCorrect":true}]}"#,
                "{" + flatQuizV5 + "}",
                "{" + flatQuizV5 + #","questionResults":"none"}"#) { json in
            (try? decode(QuizAttemptResult.self, json)).map { String(describing: $0.questionResults.map(\.questionId)) } },
        carried("#29 QuizQuestionResult.isCorrect",
                #"{"questionId":"q1","selectedChoiceId":"a","correctChoiceId":"a","isCorrect":true}"#,
                #"{"questionId":"q1","selectedChoiceId":"a","correctChoiceId":"a"}"#,
                #"{"questionId":"q1","selectedChoiceId":"a","correctChoiceId":"a","isCorrect":"yes"}"#) { json in
            (try? decode(QuizQuestionResult.self, json)).map { String(describing: $0.isCorrect) } },
        carried("#30 Chapter.number",
                "{" + chapterSparse + #","number":1,"examples":[]}"#,
                "{" + chapterSparse + #","examples":[]}"#,
                "{" + chapterSparse + #","number":"1","examples":[]}"#) { json in
            (try? decode(Chapter.self, json)).map { String(describing: $0.number) } },
        carried("#33 Chapter.examples",
                "{" + chapterSparse + #","number":1,"examples":[]}"#,
                "{" + chapterSparse + #","number":1}"#,
                "{" + chapterSparse + #","number":1,"examples":"none"}"#) { json in
            (try? decode(Chapter.self, json)).map { String(describing: $0.examples.count) } },
        carried("#38 SearchIndexBook.chapters (canonical cache; absent stays absent)",
                #"{"books":[{"bookId":"b1","title":"T","chapters":[{"chapterId":"c1","number":1,"title":"t"}]}]}"#,
                #"{"books":[{"bookId":"b1","title":"T"}]}"#,
                #"{"books":[{"bookId":"b1","title":"T","chapters":"none"}]}"#) { json in
            searchChaptersAfterRoundTrip(json) },
        carried("#39 SearchIndexDocument.chapters (legacy untyped entry)",
                #"{"bookId":"b1","title":"T","chapters":[{"chapterId":"c1","number":1,"title":"t"}]}"#,
                #"{"bookId":"b1","title":"T"}"#,
                #"{"bookId":"b1","title":"T","chapters":"none"}"#) { json in
            (try? decode(SearchIndexDocument.self, json)).map { String(describing: $0.chapters.count) } },
        carried("#40 ProgressOverviewItem.totalChapters (absent stays absent through the cache)",
                #"{"books":[{"bookId":"b1","currentChapterNumber":2,"totalChapters":9}]}"#,
                #"{"books":[{"bookId":"b1","currentChapterNumber":2}]}"#,
                #"{"books":[{"bookId":"b1","currentChapterNumber":2,"totalChapters":"9"}]}"#) { json in
            progressTotalAfterRoundTrip(json) },
        carried("SYNC-8 ProgressOverviewItem.currentChapterNumber",
                #"{"books":[{"bookId":"b1","currentChapterNumber":2,"completedChapters":[1]}]}"#,
                #"{"books":[{"bookId":"b1","completedChapters":[1]}]}"#,
                #"{"books":[{"bookId":"b1","currentChapterNumber":"2","completedChapters":[1]}]}"#) { json in
            (try? decode(ProgressOverviewResponse.self, json)).flatMap { $0.progress.first }.map { String(describing: $0.currentChapterNumber) } },
        carried("#46 NotebookEntry.bookId",
                #"{"id":"e1","bookId":"b1","type":"note","content":"x"}"#,
                #"{"id":"e1","type":"note","content":"x"}"#,
                #"{"id":"e1","bookId":7,"type":"note","content":"x"}"#) { json in
            (try? decode(NotebookEntry.self, json)).map { String(describing: $0.bookId) } },
        carried("#50 Dashboard insightPointsBalance (deployed aggregate)",
                "{" + aggregateBase + #","progress":[],"insightPointsBalance":140}"#,
                "{" + aggregateBase + #","progress":[]}"#,
                "{" + aggregateBase + #","progress":[],"insightPointsBalance":"140"}"#) { json in
            (try? decode(DashboardResponse.self, json)).map { String(describing: $0.dashboard.flowPoints) } },
        carried("#51 Dashboard books started (deployed aggregate progress)",
                "{" + aggregateBase + #","insightPointsBalance":140,"progress":[{"bookId":"b1"}]}"#,
                "{" + aggregateBase + #","insightPointsBalance":140}"#,
                "{" + aggregateBase + #","insightPointsBalance":140,"progress":"none"}"#) { json in
            (try? decode(DashboardResponse.self, json)).map { String(describing: $0.dashboard.booksStarted) } },
        carried("#53 FlowLedgerEntry.amount",
                #"{"transactionId":"t1","direction":"earn","amount":5,"sourceType":"quiz","title":"d"}"#,
                #"{"transactionId":"t1","direction":"earn","sourceType":"quiz","title":"d"}"#,
                #"{"transactionId":"t1","direction":"earn","amount":"5","sourceType":"quiz","title":"d"}"#) { json in
            (try? decode(FlowLedgerEntry.self, json)).map { String(describing: $0.amount) } },
        carried("#56 UserScenario.bookId",
                #"{"submissionId":"s1","bookId":"b1","chapterNumber":2,"title":"t","status":"pending"}"#,
                #"{"submissionId":"s1","chapterNumber":2,"title":"t","status":"pending"}"#,
                #"{"submissionId":"s1","bookId":7,"chapterNumber":2,"title":"t","status":"pending"}"#) { json in
            (try? decode(UserScenario.self, json)).map { String(describing: $0.bookId) } },
        carried("#57 UserScenario.chapterNumber",
                #"{"submissionId":"s1","bookId":"b1","chapterNumber":2,"title":"t","status":"pending"}"#,
                #"{"submissionId":"s1","bookId":"b1","title":"t","status":"pending"}"#,
                #"{"submissionId":"s1","bookId":"b1","chapterNumber":"2","title":"t","status":"pending"}"#) { json in
            (try? decode(UserScenario.self, json)).map { String(describing: $0.chapterNumber) } },
        carried("#66 ScenariosResponse.mySubmissions",
                #"{"approvedScenarios":[],"mySubmissions":[{"submissionId":"s1","title":"t","status":"pending"}],"points":0}"#,
                #"{"approvedScenarios":[],"points":0}"#,
                #"{"approvedScenarios":[],"mySubmissions":"none","points":0}"#) { json in
            (try? decode(ScenariosResponse.self, json)).map { String(describing: $0.scenarios.count) } },
        carried("#67 Commitment.bookId",
                #"{"commitmentId":"c1","bookId":"b1","chapterNumber":2,"ifThenPlan":"If x, then y","status":"active"}"#,
                #"{"commitmentId":"c1","chapterNumber":2,"ifThenPlan":"If x, then y","status":"active"}"#,
                #"{"commitmentId":"c1","bookId":7,"chapterNumber":2,"ifThenPlan":"If x, then y","status":"active"}"#) { json in
            (try? decode(Commitment.self, json)).map { String(describing: $0.bookId) } },
    ]

    @Test("each carried site's complete body decodes to a value", arguments: rows)
    func completeBodyDecodes(row: CarriedDecodeRow) {
        let read = row.read(row.present)
        #expect(read != nil && read != "nil", "\(row.site) read \(read ?? "a failed decode")")
    }

    @Test("a carried site's missing field fails the decode or reads as unknown", arguments: rows)
    func missingFieldIsNeverAPlausibleValue(row: CarriedDecodeRow) {
        let read = row.read(row.missing)
        #expect(read == nil || read == "nil", "\(row.site) MISSING read as \(read ?? "")")
    }

    @Test("a carried site's mistyped field fails the decode or reads as unknown", arguments: rows)
    func mistypedFieldIsNeverAPlausibleValue(row: CarriedDecodeRow) {
        let read = row.read(row.mistyped)
        #expect(read == nil || read == "nil", "\(row.site) MISTYPED read as \(read ?? "")")
    }

    @Test("the deployed shapes the required fields leave alone still decode")
    func deployedOptionalShapesStillDecode() throws {
        // An unanchored capture: the key is sent with a null book, the confirmed "no book".
        let capture = try decode(NotebookEntry.self, #"{"id":"cap-1","type":"capture","bookId":null,"content":"x"}"#)
        #expect(capture.bookId.isEmpty)
        // A deployed `type:"book"` search document never carries chapters; its
        // chapters arrive as chapter documents (search-index-builder.ts:60-69).
        let index = try decode(SearchIndexResponse.self, #"""
        [{"id":"book:b1","type":"book","bookId":"b1","bookTitle":"T","author":"A","text":"T by A","tags":[],"categories":[]},
         {"id":"chapter:b1:1","type":"chapter","bookId":"b1","bookTitle":"T","author":"A","chapterNumber":1,"chapterTitle":"One","text":"x","tags":[],"categories":[]}]
        """#)
        #expect(index.books.map(\.bookId) == ["b1"])
        #expect(index.books.first?.chapters.map(\.number) == [1])
        // A submission the deployed list sends names neither book nor chapter; both are unknown.
        let listed = try decode(ScenariosResponse.self, #"{"approvedScenarios":[],"mySubmissions":[{"submissionId":"s1","title":"t","status":"pending"}]}"#)
        #expect(listed.scenarios.first?.bookId == nil)
        #expect(listed.scenarios.first?.chapterNumber == nil)
        // A measured total survives the cache; the deployed absence stays unknown.
        #expect(progressTotalAfterRoundTrip(#"{"books":[{"bookId":"b1","currentChapterNumber":2,"totalChapters":9}]}"#) == "9")
    }
}
