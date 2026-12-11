import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit
import Persistence
import os

// The applied-learning surfaces against the DEPLOYED route behaviour (backend
// ef6f6a7ee), fed as real HTTP status + body through the production `APIClient`
// (`ApplySurfaceRouteStub.swift`):
//  - me/journeys/[journeyId]/route.ts:15-61 (GET; `progress` absent = not
//    started), start/route.ts:14-42 (POST → {journey:<flat item>, started:true};
//    400 max_journeys :30-32; 409 already_started :35-37)
//  - events/active/route.ts:16-43, me/events/[eventId]/join/route.ts:13-42,
//    me/events/[eventId]/progress/route.ts:12-25 (GET only; 404 not_joined)
//  - me/commitments/route.ts:21-97 (409 commitment_exists :38-41; 400 invalid_plan :34-36)
//  - me/books/[bookId]/chapters/[chapterNumber]/scenarios/route.ts:148-441
//    (POST → {submission, points} :427-440; 429 submission_limit :220-224)

private let detailBooks = #"""
"books":[{"bookId":"b1","order":1,"reason":"Start.","title":"Atomic Habits","author":"James Clear","coverImage":null,"category":"c","completed":false},
         {"bookId":"b2","order":2,"reason":"Then.","title":"The Power of Habit","author":"","coverImage":null,"category":"c","completed":false}]
"""#

private func journeyDetail(progress: String?) -> String {
    let progressPart = progress.map { #","progress":\#($0)"# } ?? ""
    return #"{"journey":{"journeyId":"j-1","title":"Habits","description":"d","category":"c","difficulty":"d","estimatedWeeks":4,"#
        + detailBooks + #","badge":{"badgeId":"jb","name":"Habit Architect","icon":"repeat"},"bonusIP":300,"#
        + ##""coverGradient":["#111111","#222222"]\##(progressPart)}}"##
}

private let flatProgress = #"""
{"userId":"u-1","journeyId":"j-1","startedAt":"2026-09-26T12:00:00.000Z","currentBookIndex":0,"completedBookIds":[],
 "completedAt":null,"createdAt":"2026-09-26T12:00:00.000Z","updatedAt":"2026-09-26T12:00:00.000Z"}
"""#

private func catalogItem() -> JourneyCatalogItem {
    JourneyCatalogItem(
        journeyId: "j-1", title: "Habits", description: "d", durationWeeks: 4,
        books: [
            JourneyBookEntry(bookId: "b1", title: nil, author: nil, cover: nil, reason: "Start.", order: 1),
            JourneyBookEntry(bookId: "b2", title: nil, author: nil, cover: nil, reason: "Then.", order: 2),
        ],
        completionBadge: nil, bonusFlowPoints: 300, gradient: nil
    )
}

// MARK: - Journeys

@Suite("Journeys — deployed HTTP")
@MainActor
struct JourneysHTTPTests {

    @Test("not started reads as 'not started'; start decodes the flat item; 409 re-reads; max_journeys is shown")
    func journeyStartDecodesFlatItemAndConflictRefetches() async throws {
        let (client, host) = ApplyRouteStub.client([
            "GET /book/me/journeys/j-1": [.json(200, journeyDetail(progress: nil))],
            "POST /book/me/journeys/j-1/start": [.json(200, #"{"journey":\#(flatProgress),"started":true}"#)],
        ])
        let repo = JourneysRepository(apiClient: client)
        let model = JourneyDetailModel(journey: catalogItem(), repository: repo, celebrationPresenter: CelebrationPresenter())
        await model.refresh()
        #expect(!model.isEnrolled)
        guard case .loaded(let notStarted) = model.loadState else {
            Issue.record("A detail without progress must load, got \(model.loadState)")
            return
        }
        #expect(!notStarted.isStarted)
        #expect(model.displayBooks.map(\.title) == ["Atomic Habits", "The Power of Habit"])

        await model.start()
        #expect(model.isEnrolled)
        #expect(model.currentBookIndex == 0)
        #expect(model.startError == nil)
        // The detail's books (with titles) survive the flat start answer.
        #expect(model.activeBook?.title == "Atomic Habits")

        // A 409 already_started is not an error: the detail is re-read.
        let startedDetail = journeyDetail(progress:
            #"{"journeyId":"j-1","startedAt":"2026-09-01T00:00:00.000Z","currentBookIndex":1,"completedBookIds":["b1"],"completedAt":null}"#)
        ApplyRouteStub.set("POST /book/me/journeys/j-1/start", [.error(409, "already_started", "You already started this journey")], host: host)
        ApplyRouteStub.set("GET /book/me/journeys/j-1", [.json(200, startedDetail)], host: host)
        let again = try await repo.startJourney(id: "j-1")
        #expect(again.isStarted)
        #expect(again.currentBookIndex == 1)
        #expect(ApplyRouteStub.requests(host: host).last?.method == "GET")

        // A 400 max_journeys is a named refusal with the server's meaning.
        let (fullClient, _) = ApplyRouteStub.client([
            "GET /book/me/journeys/j-1": [.json(200, journeyDetail(progress: nil))],
            "POST /book/me/journeys/j-1/start": [.error(400, "max_journeys", "You can have at most 3 active journeys")],
        ])
        let full = JourneyDetailModel(
            journey: catalogItem(), repository: JourneysRepository(apiClient: fullClient),
            celebrationPresenter: CelebrationPresenter()
        )
        await full.refresh()
        await full.start()
        #expect(full.startError == "You can have at most 3 active journeys")
        #expect(!full.isEnrolled)
        if case .loaded = full.loadState { } else { Issue.record("A refusal must not blank the journey") }
    }

    @Test("the journeys list owns one detail model per journey; reopening reuses it")
    func journeyDetailModelIsReusedPerJourney() {
        let model = JourneysModel(
            repository: JourneysRepository(apiClient: ApplyRouteStub.client([:]).client),
            celebrationPresenter: CelebrationPresenter()
        )
        let first = model.detailModel(for: catalogItem())
        let second = model.detailModel(for: catalogItem())
        #expect(first === second)
    }
}

// MARK: - Seasonal events

@Suite("Seasonal events — deployed HTTP")
@MainActor
struct SeasonalEventHTTPTests {

    private static let definition = #"""
    "eventId":"autumn","title":"Autumn Sprint","description":"Ten chapters.","startDate":"2026-09-15T00:00:00.000Z",
    "endDate":"2099-10-15T00:00:00.000Z","books":["b1"],"dailyChapterTarget":2,"targetChapters":10,
    "badge":{"badgeId":"event-autumn","name":"Autumn Reader","icon":"leaf"},"bonusIP":200
    """#
    private static let participation = #"""
    {"userId":"u-1","eventId":"autumn","joinedAt":"2026-09-20T08:00:00.000Z","dailyProgress":{},"totalChaptersCompleted":3,
     "completed":false,"completedAt":null,"badgeAwarded":false,"ipBonusAwarded":false,
     "createdAt":"2026-09-20T08:00:00.000Z","updatedAt":"2026-09-26T08:00:00.000Z"}
    """#

    @Test("join is a POST to /join; the joined state shown is the feed's participation; 404 not_joined reads as not joined")
    func joinedStateComesFromTheServer() async throws {
        let (client, host) = ApplyRouteStub.client([
            "GET /book/events/active": [
                .json(200, #"{"events":[{\#(Self.definition)}]}"#),
                .json(200, #"{"events":[{\#(Self.definition),"participation":\#(Self.participation)}]}"#),
            ],
            "POST /book/me/events/autumn/join": [.json(200, #"{"participation":\#(Self.participation),"isNew":true}"#)],
            "GET /book/me/events/autumn/progress": [.error(404, "not_joined", "You haven't joined this event")],
        ])
        let repo = SeasonalEventRepository(apiClient: client)
        #expect(try await repo.fetchEventProgress(eventId: "autumn").value == nil) // 404 not_joined

        let model = SeasonalEventModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        await model.refresh()
        guard case .loaded(let event, let progress) = model.loadState else {
            Issue.record("Expected .loaded, got \(model.loadState)")
            return
        }
        #expect(event?.hasJoined == false)
        #expect(progress == nil)
        #expect(model.secondsRemaining != nil)

        model.join()
        await waitUntil { !model.isJoining && { if case .loaded(let e, _) = model.loadState { return e?.hasJoined == true } else { return false } }() }
        guard case .loaded(let joined, let joinedProgress) = model.loadState else {
            Issue.record("Expected .loaded after join")
            return
        }
        #expect(joined?.hasJoined == true)
        #expect(joinedProgress?.totalChaptersCompleted == 3)
        let methods = ApplyRouteStub.requests(host: host).map { "\($0.method) \($0.path)" }
        #expect(methods.contains("POST /book/me/events/autumn/join"))
        #expect(!methods.contains { $0.hasPrefix("POST") && $0.hasSuffix("/progress") })
    }
}

// MARK: - Commitments

@Suite("Commitments — deployed HTTP")
@MainActor
struct CommitmentsHTTPTests {

    private static let existing = #"""
    {"userId":"u-1","commitmentId":"c-1","bookId":"b1","chapterNumber":2,"ifThenPlan":"If I pour coffee, then I read one page.",
     "commitDate":"2026-09-20T08:00:00.000Z","followUpDate":"2099-09-23T08:00:00.000Z","followUpDays":3,"status":"active",
     "followThroughReflection":null,"followThroughSubmittedAt":null,"ipAwarded":0,"notificationSentAt":null,
     "createdAt":"2026-09-20T08:00:00.000Z","updatedAt":"2026-09-20T08:00:00.000Z"}
    """#

    @Test("409 commitment_exists and 400 invalid_plan each produce their own honest state")
    func commitmentRefusalsAreNamed() async throws {
        let (client, host) = ApplyRouteStub.client([
            "GET /book/me/commitments": [.json(200, #"{"commitments":[\#(Self.existing)]}"#)],
            "POST /book/me/commitments": [
                .error(409, "commitment_exists", "An active commitment already exists for this chapter"),
                .error(400, "invalid_plan", "ifThenPlan must be 10-500 characters"),
            ],
        ])
        let model = CommitmentsModel(repository: CommitmentRepository(apiClient: client))
        let draft = CommitmentDraft(bookId: "b1", chapterNumber: 2, trigger: "I pour coffee", action: "I read one page")
        let exists = await model.create(draft)
        #expect(exists == .refused(.alreadyExists))
        // The server's existing commitment is what the chapter now shows.
        #expect(model.activeCommitment(bookId: "b1", chapterNumber: 2)?.id == "c-1")
        let invalid = await model.create(draft)
        #expect(invalid == .refused(.invalid(message: "ifThenPlan must be 10-500 characters")))
        let posts = ApplyRouteStub.requests(host: host).filter { $0.method == "POST" }
        #expect(posts.count == 2)
        #expect(posts.allSatisfy { $0.idempotencyKey != nil })
        #expect(posts.first?.bodyObject?["chapterNumber"] as? Int == 2)
    }
}

// MARK: - Scenarios

@Suite("Scenarios — deployed HTTP")
@MainActor
struct ScenariosHTTPTests {

    private static let submission = #"""
    {"submission":{"submissionId":"s-9","title":"Coffee page","scenario":"Maya pours coffee every morning and reads one page.",
     "whatToDo":"Read a page while the coffee brews.","whyItMatters":"It anchors a new habit to an old one.","scope":"personal",
     "status":"pending","createdAt":"2026-09-26T12:00:00.000Z"},"points":140}
    """#
    private static let listed = #"""
    {"approvedScenarios":[{"id":"community-s7","title":"Desk reset","scope":"work","scenario":"s","whatToDo":"w","whyItMatters":"y"}],
     "mySubmissions":[{"submissionId":"s-9","title":"Coffee page","scenario":"Maya pours coffee every morning and reads one page.",
       "whatToDo":"Read a page while the coffee brews.","whyItMatters":"It anchors a new habit to an old one.","scope":"personal",
       "status":"pending","createdAt":"2026-09-26T12:00:00.000Z","reviewedAt":null,"reviewNotes":null}],"points":140}
    """#
    private static let empty = #"{"approvedScenarios":[],"mySubmissions":[],"points":140}"#

    /// One minute before the listed submission `s-9` was created: an
    /// unconfirmed send at this time can have created it.
    private static let sendTime = ISO8601DateFormatter().date(from: "2026-09-26T11:59:00Z")!

    private func filledModel(_ client: APIClient, now: Date = sendTime) -> ScenariosModel {
        let model = ScenariosModel(
            repository: ScenarioRepository.withSubmissionGatesOpen(apiClient: client), bookId: "b1", chapterNumber: 2, now: { now }
        )
        model.title = "Coffee page"
        model.scenario = "Maya pours coffee every morning and reads one page."
        model.whatToDo = "Read a page while the coffee brews."
        model.whyItMatters = "It anchors a new habit to an old one."
        model.selectedScope = .personal
        return model
    }

    @Test("a 2xx {submission, points} is accepted with the server's status")
    func scenarioSubmitDecodesSubmissionEnvelope() async throws {
        let (client, host) = ApplyRouteStub.client([
            "POST /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.submission)],
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.listed)],
        ])
        let model = filledModel(client)
        await model.submitScenario()
        guard case .accepted(let accepted) = model.submitState else {
            Issue.record("Expected .accepted, got \(model.submitState)")
            return
        }
        #expect(accepted.id == "s-9")
        #expect(accepted.status == .pending)
        #expect(model.title.isEmpty) // the draft is cleared only once accepted
        let post = try #require(ApplyRouteStub.requests(host: host).first { $0.method == "POST" })
        #expect(Set(post.bodyObject?.keys.map { $0 } ?? []) == ["title", "scenario", "whatToDo", "whyItMatters", "scope"])
    }

    @Test("a 2xx whose body does not decode is still accepted: 'details unavailable' plus a refetch")
    func a2xxWithUndecodableBodyIsAccepted() async throws {
        let (client, host) = ApplyRouteStub.client([
            "POST /book/me/books/b1/chapters/2/scenarios": [.json(201, #"{"scenario":{"unexpected":true}}"#)],
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.listed)],
        ])
        let model = filledModel(client)
        await model.submitScenario()
        #expect(model.submitState == .acceptedDetailsUnavailable)
        #expect(model.submitError == nil)
        #expect(model.myScenarios.map(\.id) == ["s-9"]) // refetched from the server
        let methods = ApplyRouteStub.requests(host: host).map(\.method)
        #expect(methods == ["POST", "GET"])
    }

    @Test("an unknown outcome keeps the draft and re-reads submissions before any resend")
    func unknownOutcomeChecksSubmissionsBeforeResubmit() async throws {
        let (client, host) = ApplyRouteStub.client([
            "POST /book/me/books/b1/chapters/2/scenarios": [.offline],
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.listed)],
        ])
        let model = filledModel(client)
        await model.submitScenario()
        #expect(model.submitState == .mayHaveBeenSubmitted)
        #expect(model.title == "Coffee page") // draft kept
        #expect(model.submitError?.contains("may or may not have been submitted") == true)
        // The send did arrive (the server lists it): the retry spends nothing.
        await model.submitScenario()
        if case .accepted(let found) = model.submitState { #expect(found.id == "s-9") } else {
            Issue.record("Expected the listed submission, got \(model.submitState)")
        }
        let posts = ApplyRouteStub.requests(host: host).filter { $0.method == "POST" }
        #expect(posts.count == 1)

        // When the server does NOT list it, the resend goes out once.
        let (client2, host2) = ApplyRouteStub.client([
            "POST /book/me/books/b1/chapters/2/scenarios": [.offline, .json(200, Self.submission)],
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.empty)],
        ])
        let model2 = filledModel(client2)
        await model2.submitScenario()
        await model2.submitScenario()
        if case .accepted = model2.submitState { } else { Issue.record("Expected .accepted, got \(model2.submitState)") }
        let methods2 = ApplyRouteStub.requests(host: host2).map(\.method)
        #expect(methods2.prefix(3) == ["POST", "GET", "POST"])
    }

    @Test("503 throttled stays a failure; only points_award_contended may have been submitted (V8-04)")
    func throttledSubmitStaysAFailure() async throws {
        let (client, _) = ApplyRouteStub.client([
            "POST /book/me/books/b1/chapters/2/scenarios": [.error(503, "throttled", "Busy")],
        ])
        let model = filledModel(client)
        await model.submitScenario()
        #expect(model.submitState == .failed(message: "Busy"))
        #expect(model.submitError == "Busy")
    }

    @Test("429 submission_limit is a refusal with the server's message, never 'submitted'")
    func submissionLimitIsARefusal() async throws {
        let (client, _) = ApplyRouteStub.client([
            "POST /book/me/books/b1/chapters/2/scenarios": [.error(429, "submission_limit", "Daily limit reached")],
        ])
        let model = filledModel(client)
        await model.submitScenario()
        if case .refused = model.submitState { } else { Issue.record("Expected .refused, got \(model.submitState)") }
        #expect(model.title == "Coffee page")
    }

    @Test("community rows exist only with an injected Report action")
    func communityScenariosRenderOnlyWithInjectedReportAction() async throws {
        let (client, _) = ApplyRouteStub.client([
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.listed)],
        ])
        let model = ScenariosModel(repository: ScenarioRepository(apiClient: client), bookId: "b1", chapterNumber: 2)
        await model.refresh()
        #expect(model.communityScenarios.count == 1)
        #expect(model.communityRows(reportAction: nil) == nil)
        let action: CommunityScenarioReportAction = { _ in }
        #expect(model.communityRows(reportAction: action)?.count == 1)
    }

    @Test("a community report carries contentType community_scenario and the row id")
    func reportCarriesCommunityScenarioContentType() async throws {
        let (client, _) = ApplyRouteStub.client([
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.listed)],
        ])
        let model = ScenariosModel(repository: ScenarioRepository(apiClient: client), bookId: "b1", chapterNumber: 2)
        await model.refresh()
        let target = try #require(model.communityRows(reportAction: { _ in })?.first)
        #expect(target.contentType == "community_scenario")
        #expect(target.contentId == "community-s7")
    }
}

// MARK: - Chapter apply sheet

@Suite("Chapter apply sheet")
@MainActor
struct ChapterApplySheetTests {

    @Test("with no injected builder the sheet has no reflections part")
    func applySheetDrawsNoReflectionsPartWithoutABuilder() {
        #expect(ChapterApplySheet.parts(reflectionsInjected: false) == [.commitment, .scenarios])
        #expect(ChapterApplySheet.parts(reflectionsInjected: true) == [.commitment, .scenarios, .reflections])
    }

    @Test("the hub gives one model per chapter, scoped to that (bookId, chapter)")
    func hubReusesOneModelPerChapter() {
        let client = ApplyRouteStub.client([:]).client
        let hub = ChapterApplyHub(
            scenarioRepository: ScenarioRepository(apiClient: client),
            commitments: CommitmentsModel(repository: CommitmentRepository(apiClient: client))
        )
        let first = hub.model(bookId: "b1", chapterNumber: 2)
        #expect(first === hub.model(bookId: "b1", chapterNumber: 2))
        #expect(first !== hub.model(bookId: "b1", chapterNumber: 3))
        #expect(first.scenarios.bookId == "b1" && first.scenarios.chapterNumber == 2)
        #expect(first.commitmentContext == CommitmentsView.CreateContext(bookId: "b1", chapterNumber: 2))
    }
}

// MARK: - Source pins (CL-109, OD-07, CL-065 client halves)

@Suite("Applied-learning source pins")
struct ApplySurfaceSourcePins {

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Every production Swift source outside the schema owner (Persistence).
    private static func productionSources() throws -> [(path: String, text: String)] {
        let packages = repoRoot.appendingPathComponent("Packages")
        guard let walker = FileManager.default.enumerator(at: packages, includingPropertiesForKeys: nil) else { return [] }
        var found: [(String, String)] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let path = url.path
            guard path.contains("/Sources/"), !path.contains("/.build/"),
                  !path.contains("/Packages/Persistence/") else { continue }
            found.append((path, try String(contentsOf: url, encoding: .utf8)))
        }
        return found
    }

    @Test("the scan reaches the sources it claims to check")
    func scanIsNotEmpty() throws {
        let sources = try Self.productionSources()
        #expect(sources.count > 300)
        #expect(sources.contains { $0.path.hasSuffix("Networking/Endpoint.swift") })
        #expect(sources.contains { $0.path.hasSuffix("Scenarios/ScenarioRepository.swift") })
    }

    @Test("no source posts to /book/me/events/{id}/progress (the route is GET-only)")
    func sourceHasNoEventProgressPost() throws {
        let post = try NSRegularExpression(pattern: #"\.post[^\n]*/book/me/events/[^\n]*/progress"#)
        for source in try Self.productionSources() {
            let range = NSRange(source.text.startIndex..., in: source.text)
            #expect(post.firstMatch(in: source.text, range: range) == nil, "\(source.path) posts event progress")
            #expect(!source.text.contains("postEventProgress"), "\(source.path) names postEventProgress")
        }
    }

    @Test("no source requests GET /book/me/commitments/{id} (there is no item GET)")
    func sourceHasNoCommitmentItemGet() throws {
        for source in try Self.productionSources() {
            #expect(!source.text.contains(#"method: .get, path: "/book/me/commitments/"#), "\(source.path)")
            #expect(!source.text.contains("getCommitment(id:"), "\(source.path)")
        }
    }

    @Test("no production path writes a commitment or scenario outbox row or a local- placeholder")
    func noProductionPathInsertsOutboxRows() throws {
        for source in try Self.productionSources() {
            #expect(!source.text.contains("PendingCommitmentUpload("), "\(source.path) writes a commitment outbox row")
            #expect(!source.text.contains("PendingScenarioUpload("), "\(source.path) writes a scenario outbox row")
        }
        let engagement = try Self.productionSources().filter {
            $0.path.contains("/Commitments/") || $0.path.contains("/Scenarios/")
        }
        #expect(!engagement.isEmpty)
        for source in engagement {
            #expect(!source.text.contains(#"id: "local-"#), "\(source.path) mints a local- placeholder")
        }
    }
}

// MARK: - Route stub (real APIClient)

// Serves deployed-shape answers through the REAL `APIClient` (its retry policy,
// its `ErrorEnvelope` mapping, its decode step), one table per unique host so
// parallel tests never share answers, and records every request it saw.
//
// An answer is a status + body, or a transport failure (`URLError`), which the
// client maps to `AppError.offline` (`APIClient.swift` `mapToOffline`).

struct StubAnswer: Sendable {
    let status: Int
    let body: Data
    let failure: URLError.Code?

    static func json(_ status: Int, _ body: String) -> StubAnswer {
        StubAnswer(status: status, body: Data(body.utf8), failure: nil)
    }

    static func error(_ status: Int, _ code: String, _ message: String = "refused") -> StubAnswer {
        json(status, #"{"error":{"code":"\#(code)","message":"\#(message)","requestId":"req-1"}}"#)
    }

    static let offline = StubAnswer(status: 0, body: Data(), failure: .notConnectedToInternet)
}

struct RecordedRequest: Sendable, Equatable {
    let method: String
    let path: String
    let body: Data?
    let idempotencyKey: String?

    var bodyObject: [String: Any]? {
        guard let body, let object = try? JSONSerialization.jsonObject(with: body) else { return nil }
        return object as? [String: Any]
    }
}

final class ApplyRouteStub: URLProtocol, @unchecked Sendable {

    private struct HostState {
        /// "METHOD path" → queued answers; the last one repeats.
        var answers: [String: [StubAnswer]] = [:]
        var requests: [RecordedRequest] = []
    }

    // concurrency-invariant: every read and write of `hosts` goes through this lock.
    private static let hosts = OSAllocatedUnfairLock(initialState: [String: HostState]())

    /// A real `APIClient` (no retries) whose requests this stub answers.
    static func client(_ routes: [String: [StubAnswer]]) -> (client: APIClient, host: String) {
        let host = "apply-\(UUID().uuidString.lowercased()).chapterflow.test"
        hosts.withLock { $0[host] = HostState(answers: routes) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApplyRouteStub.self]
        let client = APIClient(
            baseURL: URL(string: "https://\(host)")!,
            tokenProvider: ApplyStubToken(),
            session: URLSession(configuration: configuration),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
        return (client, host)
    }

    /// Replaces the answers for one route mid-test.
    static func set(_ key: String, _ answers: [StubAnswer], host: String) {
        hosts.withLock { $0[host]?.answers[key] = answers }
    }

    static func requests(host: String) -> [RecordedRequest] {
        hosts.withLock { $0[host]?.requests ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let method = request.httpMethod ?? "GET"
        // The path after the API base (`/book/...`).
        let path = url.path
        let body = request.httpBody ?? request.httpBodyStream.map(Self.drain)
        let answer: StubAnswer = Self.hosts.withLock { state in
            state[host]?.requests.append(RecordedRequest(
                method: method, path: path, body: body,
                idempotencyKey: request.value(forHTTPHeaderField: "Idempotency-Key")
            ))
            // The route key is "METHOD /book/..."; match it as a path suffix (the
            // client prefixes the API base path), longest key first.
            let keys = state[host].map { Array($0.answers.keys) } ?? []
            let candidates = keys.filter { key in
                let parts = key.split(separator: " ", maxSplits: 1).map(String.init)
                return parts.count == 2 && parts[0] == method && path.hasSuffix(parts[1])
            }
            guard let key = candidates.max(by: { $0.count < $1.count }),
                  var queue = state[host]?.answers[key], let first = queue.first else {
                return .error(404, "not_found", "no stub for \(method) \(path)")
            }
            if queue.count > 1 { queue.removeFirst(); state[host]?.answers[key] = queue }
            return first
        }
        if let failure = answer.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func drain(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

private struct ApplyStubToken: TokenProviding {
    func validToken() async throws -> String? { "apply-seam-token" }
    func refresh() async throws { throw AppError.unauthenticated }
    func stepUp() async throws { throw AppError.unauthenticated }
    func reportSessionError(_ error: AppError) async {}
}
