import Testing
import Foundation
@testable import Models

// MARK: - Deployed-shape contract tests: the applied-learning surfaces (W2-SURFACES)
//
// Journeys, seasonal events, commitments and scenario submissions. Every fixture
// is copied from what the DEPLOYED route source returns (backend ef6f6a7ee);
// provenance is noted per suite.

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder.chapterFlow.decode(T.self, from: Data(json.utf8))
}

private func caseName(_ status: CommitmentStatus) -> String {
    switch status {
    case .active: return "active"
    case .done: return "done"
    case .skipped: return "skipped"
    case .expired: return "expired"
    case .unknown(let raw): return "unknown(\(raw))"
    }
}

private func roundTrip<T: Codable>(_ value: T) throws -> T {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return try JSONDecoder.chapterFlow.decode(T.self, from: encoder.encode(value))
}

// Provenance: app/app/api/book/me/journeys/[journeyId]/route.ts:15-61 (GET: the
// definition spread with detail books and `progress: progress ?? undefined`,
// :53-59), start/route.ts:14-42 (POST: `{journey, started:true}`, :40, the flat
// BookUserJourneyItem of _lib/types.ts:856-865), books/journeys/route.ts:14-29
// (catalog: JourneyDefinition & {progress?}, types.ts:870-881).
@Suite("Deployed shape — journeys")
struct DeployedJourneyShapeTests {

    static let definition = #"""
    "journeyId":"j-habits","title":"Habits That Stick","description":"Build habits.","category":"productivity",
    "difficulty":"beginner","estimatedWeeks":4,
    "badge":{"badgeId":"journey-habits","name":"Habit Architect","icon":"repeat"},"bonusIP":300,
    "coverGradient":["#111111","#222222"]
    """#

    static let detailBooks = #"""
    "books":[{"bookId":"b-atomic-habits","order":1,"reason":"Start here.","title":"Atomic Habits","author":"James Clear",
              "coverImage":null,"category":"habits","completed":true},
             {"bookId":"b-power-of-habit","order":2,"reason":"Go deeper.","title":"The Power of Habit","author":"",
              "coverImage":null,"category":"habits","completed":false}]
    """#

    @Test("GET detail decodes with nested progress (started) and without it (not started)")
    func journeyDetailDecodesStartedAndNotStarted() throws {
        let started = try decode(UserJourneyResponse.self, """
        {"journey":{\(Self.definition),\(Self.detailBooks),
          "progress":{"PK":"USER#u-1","SK":"JOURNEY#j-habits","entity":"JOURNEY","userId":"u-1","journeyId":"j-habits",
                      "startedAt":"2026-09-01T00:00:00.000Z","currentBookIndex":1,"completedBookIds":["b-atomic-habits"],
                      "completedAt":null,"createdAt":"2026-09-01T00:00:00.000Z","updatedAt":"2026-09-20T00:00:00.000Z"}}}
        """).journey
        #expect(started.journeyId == "j-habits")
        #expect(started.isStarted)
        #expect(started.currentBookIndex == 1)
        #expect(started.completedBookIds == ["b-atomic-habits"])
        #expect(started.startedAt == "2026-09-01T00:00:00.000Z")
        #expect(!started.isCompleted)
        #expect(started.books.map(\.title) == ["Atomic Habits", "The Power of Habit"])
        #expect(started.books.map(\.completed) == [true, false])
        #expect(started.books[1].author == nil) // "" is the server's unknown author

        let notStarted = try decode(UserJourneyResponse.self, """
        {"journey":{\(Self.definition),\(Self.detailBooks)}}
        """).journey
        #expect(notStarted.journeyId == "j-habits")
        #expect(!notStarted.isStarted)
        #expect(notStarted.progress == nil)
        #expect(notStarted.currentBookIndex == nil)
        #expect(notStarted.completedBookIds.isEmpty)
        #expect(!notStarted.isCompleted)
        #expect(notStarted.books.count == 2)

        let completed = try decode(UserJourneyResponse.self, """
        {"journey":{\(Self.definition),\(Self.detailBooks),
          "progress":{"journeyId":"j-habits","startedAt":"2026-09-01T00:00:00.000Z","currentBookIndex":2,
                      "completedBookIds":["b-atomic-habits","b-power-of-habit"],"completedAt":"2026-09-25T00:00:00.000Z"}}}
        """).journey
        #expect(completed.isCompleted) // completedAt != nil
        #expect(try roundTrip(completed).isCompleted)
        #expect(try roundTrip(notStarted).isStarted == false)
    }

    @Test("POST start decodes {journey:<flat progress item>, started:true}")
    func journeyStartFlatItemDecodes() throws {
        let response = try decode(UserJourneyResponse.self, #"""
        {"journey":{"userId":"u-1","journeyId":"j-habits","startedAt":"2026-09-26T12:00:00.000Z","currentBookIndex":0,
                    "completedBookIds":[],"completedAt":null,"createdAt":"2026-09-26T12:00:00.000Z",
                    "updatedAt":"2026-09-26T12:00:00.000Z"},"started":true}
        """#)
        #expect(response.started == true)
        #expect(response.journey.isStarted)
        #expect(response.journey.currentBookIndex == 0)
        #expect(response.journey.completedBookIds.isEmpty)
        #expect(!response.journey.isCompleted)
    }

    @Test("the catalog decodes deployed definitions: estimatedWeeks, badge, bonusIP, coverGradient, progress")
    func journeyCatalogDecodesDeployedDefinitions() throws {
        let response = try decode(JourneysListResponse.self, """
        {"journeys":[{\(Self.definition),
                      "books":[{"bookId":"b-atomic-habits","order":1,"reason":"Start here."},
                               {"bookId":"b-power-of-habit","order":2,"reason":"Go deeper."}]},
                     {"journeyId":"j-focus","title":"Deep Focus","description":"Focus.","category":"c","difficulty":"d",
                      "estimatedWeeks":1,"books":[],"badge":{"badgeId":"journey-focus","name":"Focused","icon":"eye"},
                      "bonusIP":150,"coverGradient":["#333333","#444444"],
                      "progress":{"journeyId":"j-focus","startedAt":"2026-09-01T00:00:00.000Z","currentBookIndex":0,
                                  "completedBookIds":[],"completedAt":null}}]}
        """)
        #expect(response.journeys.count == 2)
        let habits = response.journeys[0]
        #expect(habits.durationWeeks == 4)
        #expect(habits.books.map(\.bookId) == ["b-atomic-habits", "b-power-of-habit"])
        #expect(habits.books.allSatisfy { $0.title == nil })
        #expect(habits.completionBadge?.name == "Habit Architect")
        #expect(habits.bonusFlowPoints == 300)
        #expect(habits.gradient?.startColor == "#111111")
        #expect(habits.gradient?.endColor == "#222222")
        #expect(habits.progress == nil)
        #expect(response.journeys[1].progress?.currentBookIndex == 0)
        let cached = try roundTrip(response)
        #expect(cached.journeys.map(\.durationWeeks) == [4, 1])
        #expect(cached.journeys[1].progress != nil)
    }
}

// Provenance: app/app/api/book/events/active/route.ts:16-43 ({events:[def &
// {participation?}]}), _lib/types.ts:1059-1091 (EventDefinition,
// EventParticipationItem), me/events/[eventId]/join/route.ts:13-42
// ({participation, isNew}), me/events/[eventId]/progress/route.ts:12-25
// ({progress}); dailyProgress keys are UTC days (_lib/events-repo.ts:100).
@Suite("Deployed shape — seasonal events")
struct DeployedSeasonalEventShapeTests {

    static let participation = #"""
    {"userId":"u-1","eventId":"autumn-sprint","joinedAt":"2026-09-20T08:00:00.000Z",
     "dailyProgress":{"2026-09-25":["b1-ch1","b1-ch2"],"2026-09-26":["b1-ch3"]},
     "totalChaptersCompleted":3,"completed":false,"completedAt":null,"badgeAwarded":false,"ipBonusAwarded":false,
     "createdAt":"2026-09-20T08:00:00.000Z","updatedAt":"2026-09-26T08:00:00.000Z"}
    """#

    @Test("active event, participation, join and progress answers decode the deployed keys")
    func deployedActiveEventParticipationAndJoinDecode() throws {
        let active = try decode(ActiveEventResponse.self, """
        {"events":[{"PK":"EVENT_DEF","SK":"EVENT#autumn-sprint","eventId":"autumn-sprint","title":"Autumn Sprint",
          "description":"Read ten chapters.","startDate":"2026-09-15T00:00:00.000Z","endDate":"2026-10-15T00:00:00.000Z",
          "books":["b1"],"dailyChapterTarget":2,"targetChapters":10,
          "badge":{"badgeId":"event-autumn","name":"Autumn Reader","icon":"leaf"},"bonusIP":200,"active":true,
          "createdAt":"2026-09-01T00:00:00.000Z","updatedAt":"2026-09-01T00:00:00.000Z","createdBy":"admin",
          "participation":\(Self.participation)}]}
        """)
        let event = try #require(active.event)
        #expect(event.eventId == "autumn-sprint")
        #expect(event.startsAt == "2026-09-15T00:00:00.000Z")
        #expect(event.endsAt == "2026-10-15T00:00:00.000Z")
        #expect(event.endDate != nil)
        #expect(event.dailyTarget == 2)
        #expect(event.targetChapters == 10)
        #expect(event.bonusIp == 200)
        #expect(event.badge?.name == "Autumn Reader")
        #expect(event.hasJoined)
        let progress = try #require(event.participation)
        #expect(progress.totalChaptersCompleted == 3)
        #expect(progress.completed == false)
        #expect(!progress.isCompleted)
        #expect(progress.joinedAt == "2026-09-20T08:00:00.000Z")
        let sept26 = try #require(ISO8601DateFormatter().date(from: "2026-09-26T23:30:00Z"))
        #expect(progress.chaptersCompleted(onUTCDayOf: sept26) == 1)
        let sept27 = try #require(ISO8601DateFormatter().date(from: "2026-09-27T00:30:00Z"))
        #expect(progress.chaptersCompleted(onUTCDayOf: sept27) == 0)
        #expect(try roundTrip(active).event?.participation == progress)

        let join = try decode(JoinEventResponse.self, #"{"participation":\#(Self.participation),"isNew":false}"#)
        #expect(join.participation.eventId == "autumn-sprint")
        #expect(join.isNew == false)

        let read = try decode(EventProgressResponse.self, #"{"progress":\#(Self.participation)}"#)
        #expect(read.progress == progress)
    }

    @Test("not joined, no event, unparseable date and an unknown body are each told apart")
    func eventAbsencesAreNotConflated() throws {
        let notJoined = try decode(ActiveEventResponse.self, #"""
        {"events":[{"eventId":"e","title":"E","startDate":"soon","endDate":"later","dailyChapterTarget":1,"targetChapters":5,"bonusIP":10}]}
        """#)
        let event = try #require(notJoined.event)
        #expect(!event.hasJoined)
        #expect(event.endDate == nil) // no countdown from an unparseable date
        #expect(try decode(ActiveEventResponse.self, #"{"events":[]}"#).event == nil)
        #expect(throws: (any Error).self) { try decode(ActiveEventResponse.self, #"{"evnts":[]}"#) }
        let bare = try decode(SeasonalEvent.self, #"{"eventId":"bare"}"#)
        #expect(bare.targetChapters == nil)
        #expect(bare.dailyTarget == nil)
        #expect(bare.bonusIp == nil)
        #expect(bare.endDate == nil)
    }
}

// Provenance: app/app/api/book/me/commitments/route.ts:83-97 (GET list),
// _lib/types.ts:821-838 (BookUserCommitmentItem, status active|completed|
// skipped|expired), [commitmentId]/route.ts:130-134,159 (PATCH answers).
@Suite("Deployed shape — commitments")
struct DeployedCommitmentStatusShapeTests {

    static func item(_ id: String, status: String, reflection: String = "null", outcome: String = "") -> String {
        """
        {"userId":"u-1","commitmentId":"\(id)","bookId":"b-atomic-habits","chapterNumber":2,
         "ifThenPlan":"If I pour coffee, then I read one page.","commitDate":"2026-09-20T08:00:00.000Z",
         "followUpDate":"2026-09-23T08:00:00.000Z","followUpDays":3,"status":"\(status)",
         "followThroughReflection":\(reflection),"followThroughSubmittedAt":null,\(outcome)
         "ipAwarded":0,"notificationSentAt":null,"createdAt":"2026-09-20T08:00:00.000Z","updatedAt":"2026-09-20T08:00:00.000Z"}
        """
    }

    @Test("completed, skipped and expired decode as themselves, never as active or unknown")
    func deployedCommitmentStatusesKnown() throws {
        let completedItem = Self.item(
            "c-c", status: "completed",
            reflection: #""It worked every morning.""#, outcome: #""outcome":"helped","#
        )
        let items = [Self.item("c-a", status: "active"), completedItem,
                     Self.item("c-s", status: "skipped"), Self.item("c-e", status: "expired")]
        let list = try decode(CommitmentsResponse.self, #"{"commitments":["# + items.joined(separator: ",") + "]}")
        // By case, not `==`: CommitmentStatus is RawRepresentable, so `==` compares
        // raw values and `.unknown("completed")` would equal `.done`.
        #expect(list.commitments.map { caseName($0.status) } == ["active", "done", "skipped", "expired"])
        let completed = list.commitments[1]
        #expect(completed.reflection == "It worked every morning.")
        #expect(completed.outcome == .helped)
        #expect(completed.chapterNumber == 2)
        #expect(completed.ifThenPlan == "If I pour coffee, then I read one page.")
        #expect(completed.plan == "If I pour coffee, then I read one page.")
        #expect(completed.followUpDays == 3)
        #expect(CommitmentStatus.done.rawValue == "completed")
        #expect(try roundTrip(list).commitments.map { caseName($0.status) } == ["active", "done", "skipped", "expired"])

        let patched = try decode(CommitmentResponse.self, """
        {"commitment":\(Self.item("c-c", status: "completed")),"ipAwarded":15,"balance":155}
        """)
        #expect(caseName(patched.commitment.status) == "done")
        #expect(patched.ipAwarded == 15)
        #expect(patched.balance == 155)
    }
}

// Provenance: app/app/api/book/me/books/[bookId]/chapters/[chapterNumber]/
// scenarios/route.ts:427-440 (POST answer {submission, points}).
@Suite("Deployed shape — POST …/scenarios")
struct DeployedScenarioSubmitShapeTests {

    @Test("the submit answer decodes {submission, points}")
    func scenarioSubmitEnvelopeDecodes() throws {
        let response = try decode(ScenarioResponse.self, #"""
        {"submission":{"submissionId":"4f0c-1","title":"Coffee page","scenario":"Maya pours coffee every morning and reads one page.",
                       "whatToDo":"Read a page while the coffee brews.","whyItMatters":"It anchors a new habit to an old one.",
                       "scope":"personal","status":"pending","createdAt":"2026-09-26T12:00:00.000Z"},"points":140}
        """#)
        #expect(response.submission.id == "4f0c-1")
        #expect(response.submission.status == .pending)
        #expect(response.submission.scope == .personal)
        #expect(response.points == 140)
    }

    @Test("the route's bounds count trimmed UTF-16 code units")
    func scenarioBoundsMatchTheRoute() {
        #expect(ScenarioBounds.title == 6...160)
        #expect(ScenarioBounds.scenario == 40...2500)
        #expect(ScenarioBounds.whatToDo == 20...2500)
        #expect(ScenarioBounds.whyItMatters == 20...2500)
        #expect(!ScenarioBounds.fits("  abcde  ", ScenarioBounds.title))
        #expect(ScenarioBounds.fits("abcdef", ScenarioBounds.title))
    }
}
