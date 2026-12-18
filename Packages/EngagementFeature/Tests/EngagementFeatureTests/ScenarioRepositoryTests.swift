import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import SwiftData
import Persistence
import CoreKit

// MARK: - Shared body helpers

private func makeBody(
    title: String = "Test",
    scenario: String = "My scenario",
    whatToDo: String = "Do this",
    whyItMatters: String = "Because",
    scope: String = "work"
) -> ScenarioPostBody {
    ScenarioPostBody(title: title, scenario: scenario, whatToDo: whatToDo, whyItMatters: whyItMatters, scope: scope)
}

// MARK: - Helpers

private func makeSampleScenario(
    id: String = "s-1",
    bookId: String = "book-1",
    chapterNumber: Int = 1,
    status: ScenarioStatus = .pending
) -> UserScenario {
    UserScenario(
        id: id,
        bookId: bookId,
        chapterNumber: chapterNumber,
        title: "Test Scenario",
        scenario: "In my work as an engineer...",
        whatToDo: "Apply the principle to code reviews.",
        whyItMatters: "Better code, fewer bugs.",
        scope: .work,
        status: status,
        pointsAwarded: status == .approved ? 50 : nil,
        createdAt: Date()
    )
}

private func makeRepo(
    scenarios: [UserScenario] = [],
    community: [CommunityScenario] = []
) -> ScenarioRepository {
    ScenarioRepository.makePreview(myScenarios: scenarios, community: community)
}

// MARK: - ScenarioRepositoryTests

@Suite("ScenarioRepository")
struct ScenarioRepositoryTests {

    @Test("fetchScenarios returns server response")
    func fetchScenariosReturnsList() async throws {
        let scenario = makeSampleScenario()
        let repo = makeRepo(scenarios: [scenario])

        let result = try await repo.fetchScenarios(bookId: "atomic-habits", chapterNumber: 3).value

        #expect(result.scenarios.count == 1)
        #expect(result.scenarios[0].id == "s-1")
    }

    @Test("fetchScenarios uses in-memory cache on second call")
    func fetchScenariosUsesCache() async throws {
        let repo = makeRepo(scenarios: [makeSampleScenario()])

        _ = try await repo.fetchScenarios(bookId: "atomic-habits", chapterNumber: 3)
        // Second call with same key returns cached — not an error
        let second = try await repo.fetchScenarios(bookId: "atomic-habits", chapterNumber: 3).value
        #expect(second.scenarios.count == 1)
    }

    @Test("fetchScenarios force-refresh fetches again")
    func fetchScenariosForceRefresh() async throws {
        let repo = makeRepo(scenarios: [makeSampleScenario()])

        _ = try await repo.fetchScenarios(bookId: "atomic-habits", chapterNumber: 3)
        let second = try await repo.fetchScenarios(bookId: "atomic-habits", chapterNumber: 3, forceRefresh: true).value
        #expect(second.scenarios.count == 1)
    }

    @Test("fetchScenarios isolates cache per chapter")
    func fetchScenariosIsolateCachePerChapter() async throws {
        let repo1 = makeRepo(scenarios: [makeSampleScenario(id: "ch1")])
        let repo2 = makeRepo(scenarios: [makeSampleScenario(id: "ch2")])

        let r1 = try await repo1.fetchScenarios(bookId: "book-1", chapterNumber: 1).value
        let r2 = try await repo2.fetchScenarios(bookId: "book-1", chapterNumber: 2).value

        #expect(r1.scenarios[0].id == "ch1")
        #expect(r2.scenarios[0].id == "ch2")
    }

    @Test("submitScenario returns server scenario with pending status")
    func submitScenarioReturnsServerResult() async throws {
        let repo = makeRepo()

        let result = try await repo.submitScenario(
            bookId: "atomic-habits",
            chapterNumber: 3,
            body: makeBody()
        )

        guard case .accepted(let submission) = result else {
            Issue.record("Expected the server's submission, got \(result)")
            return
        }
        #expect(submission.status == .pending)
        #expect(submission.title == "New scenario") // preview stub returns this title
    }

    @Test("submitScenario offline throws and creates no local placeholder")
    func submitScenarioOfflineCreatesLocal() async throws {
        let client = MockAPIClient()
        await client.setDefault(.failure(AppError.offline))
        let repo = ScenarioRepository(apiClient: client, modelContainer: nil)

        do {
            _ = try await repo.submitScenario(
                bookId: "book-1",
                chapterNumber: 1,
                body: makeBody(title: "Offline Title", scope: "personal")
            )
            Issue.record("An offline submit must not be reported as submitted")
        } catch AppError.offline {
            // Expected: the outcome is unknown and nothing is queued.
        }
        let recorded = await client.recordedEndpoints
        #expect(recorded.count == 1) // one attempt, no automatic retry
    }

    @Test("submitScenario offline never grants points")
    func submitScenarioNeverGrantsPoints() async throws {
        let client = MockAPIClient()
        await client.setDefault(.failure(AppError.offline))
        let repo = ScenarioRepository(apiClient: client, modelContainer: nil)

        let result = try? await repo.submitScenario(bookId: "book-1", chapterNumber: 1, body: makeBody())
        #expect(result == nil) // no placeholder, so no points either
    }

    @Test("an offline submit writes no outbox row, even with a real store")
    func offlineScenarioSubmitFailsAndWritesNoOutboxRow() async throws {
        let container = try PersistenceController(storage: .inMemory).container
        let client = MockAPIClient()
        await client.setDefault(.failure(AppError.offline))
        let repo = ScenarioRepository(apiClient: client, modelContainer: container)

        do {
            _ = try await repo.submitScenario(bookId: "book-1", chapterNumber: 1, body: makeBody())
            Issue.record("An offline submit must not be reported as submitted")
        } catch AppError.offline {}

        let context = ModelContext(container)
        #expect(try context.fetchCount(FetchDescriptor<PendingScenarioUpload>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<PendingCommitmentUpload>()) == 0)
    }

    @Test("invalidateAll clears cache")
    func invalidateAllClearsCache() async throws {
        let client = MockAPIClient()
        let resp = ScenariosResponse(scenarios: [], community: [])
        try await client.setStub(resp, for: "/book/me/books/book-1/chapters/1/scenarios")
        let repo = ScenarioRepository(apiClient: client, modelContainer: nil)

        _ = try await repo.fetchScenarios(bookId: "book-1", chapterNumber: 1)
        await repo.invalidateAll()
        // After invalidation, should re-fetch (no cached value)
        _ = try await repo.fetchScenarios(bookId: "book-1", chapterNumber: 1)

        let recorded = await client.recordedEndpoints
        #expect(recorded.count == 2)
    }
}

// MARK: - ScenarioScopeTests

@Suite("ScenarioScope — server evolution")
struct ScenarioScopeTests {
    @Test("known values decode correctly")
    func knownValues() {
        #expect(ScenarioScope(rawValue: "work") == .work)
        #expect(ScenarioScope(rawValue: "school") == .school)
        #expect(ScenarioScope(rawValue: "personal") == .personal)
    }

    @Test("unknown raw value maps to .unknown, never crashes")
    func unknownNeverCrashes() {
        let scope = ScenarioScope(rawValue: "community_pool")
        guard case .unknown(let raw) = scope else {
            Issue.record("Expected .unknown, got \(scope)")
            return
        }
        #expect(raw == "community_pool")
    }

    @Test("decodes unknown from JSON without throwing")
    func decodesUnknownFromJSON() throws {
        let json = #"{"scope":"future_value"}"#.data(using: .utf8)!
        struct ScopeWrapper: Decodable { let scope: ScenarioScope }
        let wrapper = try JSONDecoder().decode(ScopeWrapper.self, from: json)
        guard case .unknown(let raw) = wrapper.scope else {
            Issue.record("Expected .unknown")
            return
        }
        #expect(raw == "future_value")
    }

    @Test("round-trips through encode/decode")
    func roundTrips() throws {
        let scope = ScenarioScope.personal
        let data = try JSONEncoder().encode(scope)
        let decoded = try JSONDecoder().decode(ScenarioScope.self, from: data)
        #expect(decoded == scope)
    }
}

// MARK: - ScenarioStatusTests

@Suite("ScenarioStatus — server evolution")
struct ScenarioStatusTests {
    @Test("known values decode correctly")
    func knownValues() {
        #expect(ScenarioStatus(rawValue: "pending") == .pending)
        #expect(ScenarioStatus(rawValue: "approved") == .approved)
        #expect(ScenarioStatus(rawValue: "rejected") == .rejected)
    }

    @Test("unknown value maps to .unknown")
    func unknownValue() {
        let status = ScenarioStatus(rawValue: "flagged_for_review")
        guard case .unknown(let raw) = status else {
            Issue.record("Expected .unknown")
            return
        }
        #expect(raw == "flagged_for_review")
    }
}

// MARK: - ScenariosResponseTests

@Suite("ScenariosResponse — decoding")
struct ScenariosResponseTests {
    @Test("decodes full response with scenarios and community")
    func decodesFullResponse() throws {
        let json = """
        {
            "scenarios": [
                {
                    "id": "s-1",
                    "bookId": "b-1",
                    "chapterNumber": 1,
                    "title": "Test",
                    "scenario": "My scenario",
                    "whatToDo": "Do this",
                    "whyItMatters": "Because",
                    "scope": "work",
                    "status": "pending",
                    "createdAt": "2026-01-01T00:00:00Z"
                }
            ],
            "community": [
                {
                    "id": "cs-1",
                    "title": "Community one",
                    "scenario": "Community scenario",
                    "whatToDo": "Community action",
                    "whyItMatters": "Community reason",
                    "scope": "personal",
                    "authorName": "Alex K.",
                    "createdAt": "2026-01-01T00:00:00Z"
                }
            ]
        }
        """.data(using: .utf8)!

        let resp = try JSONCoding.decoder.decode(ScenariosResponse.self, from: json)
        #expect(resp.scenarios.count == 1)
        #expect(resp.community.count == 1)
        #expect(resp.scenarios[0].scope == .work)
        #expect(resp.community[0].scope == .personal)
    }

    @Test("empty community array does not throw")
    func emptyCommunityOK() throws {
        let json = #"{"scenarios":[],"community":[]}"#.data(using: .utf8)!
        let resp = try JSONCoding.decoder.decode(ScenariosResponse.self, from: json)
        #expect(resp.scenarios.isEmpty)
        #expect(resp.community.isEmpty)
    }

    @Test("malformed scenario element is dropped, good ones survive")
    func lossyDecodeDropsMalformed() throws {
        let json = """
        {
            "scenarios": [
                null,
                {
                    "id": "s-good",
                    "bookId": "b",
                    "chapterNumber": 1,
                    "title": "Good",
                    "scenario": "Good scenario",
                    "whatToDo": "Do",
                    "whyItMatters": "Why",
                    "scope": "work",
                    "status": "pending",
                    "createdAt": "2026-01-01T00:00:00Z"
                }
            ],
            "community": []
        }
        """.data(using: .utf8)!

        let resp = try JSONCoding.decoder.decode(ScenariosResponse.self, from: json)
        #expect(resp.scenarios.count == 1)
        #expect(resp.scenarios[0].id == "s-good")
    }

    @Test("unknown scope does not crash decoding")
    func unknownScopeDoesNotCrash() throws {
        let json = """
        {
            "scenarios": [
                {
                    "id": "s-1",
                    "bookId": "b-1",
                    "chapterNumber": 1,
                    "title": "T",
                    "scenario": "S",
                    "whatToDo": "W",
                    "whyItMatters": "Y",
                    "scope": "new_scope_from_future",
                    "status": "pending",
                    "createdAt": "2026-01-01T00:00:00Z"
                }
            ],
            "community": []
        }
        """.data(using: .utf8)!

        let resp = try JSONCoding.decoder.decode(ScenariosResponse.self, from: json)
        #expect(resp.scenarios.count == 1)
        guard case .unknown(let raw) = resp.scenarios[0].scope else {
            Issue.record("Expected .unknown scope")
            return
        }
        #expect(raw == "new_scope_from_future")
    }

    @Test("unknown status does not crash decoding")
    func unknownStatusDoesNotCrash() throws {
        let json = """
        {
            "scenarios": [
                {
                    "id": "s-1",
                    "bookId": "b-1",
                    "chapterNumber": 1,
                    "title": "T",
                    "scenario": "S",
                    "whatToDo": "W",
                    "whyItMatters": "Y",
                    "scope": "work",
                    "status": "under_appeal",
                    "createdAt": "2026-01-01T00:00:00Z"
                }
            ],
            "community": []
        }
        """.data(using: .utf8)!

        let resp = try JSONCoding.decoder.decode(ScenariosResponse.self, from: json)
        #expect(resp.scenarios.count == 1)
        guard case .unknown(let raw) = resp.scenarios[0].status else {
            Issue.record("Expected .unknown status")
            return
        }
        #expect(raw == "under_appeal")
    }
}

// MARK: - ScenariosModelTests

@Suite("ScenariosModel")
@MainActor
struct ScenariosModelTests {

    @Test("isFormValid false when fields empty")
    func formInvalidWhenEmpty() {
        let model = ScenariosModel(
            repository: .makePreview(),
            bookId: "book-1",
            chapterNumber: 1
        )
        #expect(!model.isFormValid)
    }

    @Test("isFormValid true when all fields filled")
    func formValidWhenFilled() {
        let model = ScenariosModel(
            repository: .makePreview(),
            bookId: "book-1",
            chapterNumber: 1
        )
        // Within the route's bounds (scenarios/route.ts:167-184).
        model.title = "My Title"
        model.scenario = "When my coffee brews each morning I open the book."
        model.whatToDo = "Read one page while I wait."
        model.whyItMatters = "It anchors a habit I keep."
        model.selectedScope = .work
        #expect(model.isFormValid)
        model.scenario = "Too short to be a scenario."
        #expect(!model.isFormValid)
    }

    @Test("isTitleOverLimit flags correctly at limit+1")
    func titleOverLimit() {
        let model = ScenariosModel(
            repository: .makePreview(),
            bookId: "book-1",
            chapterNumber: 1
        )
        // V2-22: the dead `ScenariosModel.titleLimit` is gone; the model checks `ScenarioBounds`.
        model.title = String(repeating: "a", count: ScenarioBounds.title.upperBound + 1)
        #expect(model.isTitleOverLimit)
        #expect(model.hasAnyOverLimit)
    }

    @Test("isScenarioOverLimit flags correctly at limit+1")
    func scenarioOverLimit() {
        let model = ScenariosModel(
            repository: .makePreview(),
            bookId: "book-1",
            chapterNumber: 1
        )
        model.scenario = String(repeating: "a", count: ScenarioBounds.scenario.upperBound + 1)
        #expect(model.isScenarioOverLimit)
    }

    @Test("hasAnyOverLimit false when all fields within limits")
    func noOverLimit() {
        let model = ScenariosModel(
            repository: .makePreview(),
            bookId: "book-1",
            chapterNumber: 1
        )
        model.title = "OK"
        model.scenario = "OK"
        model.whatToDo = "OK"
        model.whyItMatters = "OK"
        #expect(!model.hasAnyOverLimit)
    }

    @Test("resetForm clears all fields")
    func resetFormClearsFields() {
        let model = ScenariosModel(
            repository: .makePreview(),
            bookId: "book-1",
            chapterNumber: 1
        )
        model.title = "Something"
        model.scenario = "Scenario"
        model.whatToDo = "Action"
        model.whyItMatters = "Reason"
        model.resetForm()
        #expect(model.title.isEmpty)
        #expect(model.scenario.isEmpty)
        #expect(model.whatToDo.isEmpty)
        #expect(model.whyItMatters.isEmpty)
    }

    @Test("myScenarios empty before load")
    func myScenariosEmptyBeforeLoad() {
        let model = ScenariosModel(
            repository: .makePreview(),
            bookId: "book-1",
            chapterNumber: 1
        )
        #expect(model.myScenarios.isEmpty)
    }

    @Test("communityScenarios empty before load")
    func communityScenariosEmptyBeforeLoad() {
        let model = ScenariosModel(
            repository: .makePreview(),
            bookId: "book-1",
            chapterNumber: 1
        )
        #expect(model.communityScenarios.isEmpty)
    }
}

// MARK: - Resending after an unknown outcome (a claimed unit of user work is never silently dropped)
// Real HTTP through the production `APIClient` (`ApplyRouteStub`); shapes from `me/books/[bookId]/chapters/
// [chapterNumber]/scenarios/route.ts` (GET :148-190; POST → `{submission, points}` :427-440).

@Suite("Scenarios — resend check after an unknown outcome")
@MainActor
struct ScenarioResendCheckTests {

    private static let newSubmission = #"""
    {"submission":{"submissionId":"s-9","title":"Coffee page","scenario":"Maya pours coffee every morning and reads one page.",
     "whatToDo":"Read a page while the coffee brews.","whyItMatters":"It anchors a new habit to an old one.","scope":"personal",
     "status":"pending","createdAt":"2026-09-26T12:00:00.000Z"},"points":140}
    """#

    /// One minute before `s-9` was created.
    private static let sendTime = ISO8601DateFormatter().date(from: "2026-09-26T11:59:00Z")!

    private func filledModel(_ client: APIClient) -> ScenariosModel {
        let sent = Self.sendTime
        let model = ScenariosModel(repository: ScenarioRepository.withSubmissionGatesOpen(apiClient: client), bookId: "b1", chapterNumber: 2, now: { sent })
        model.title = "Coffee page"
        model.scenario = "Maya pours coffee every morning and reads one page."
        model.whatToDo = "Read a page while the coffee brews."
        model.whyItMatters = "It anchors a new habit to an old one."
        model.selectedScope = .personal
        return model
    }

    /// An APPROVED submission of the reader's with the same title as the draft
    /// but different text, listed with `createdAt`.
    private static func olderSameTitled(createdAt: String) -> String {
        #"""
        {"approvedScenarios":[],"mySubmissions":[{"submissionId":"s-1","title":"Coffee page",
          "scenario":"Sam drinks coffee at noon and skims a chapter summary.","whatToDo":"Skim one summary.",
          "whyItMatters":"It keeps the book in mind.","scope":"work","status":"approved",
          "createdAt":"\#(createdAt)","reviewedAt":"2026-09-20T00:00:00.000Z","reviewNotes":null}],"points":140}
        """#
    }

    @Test("an older submission that only shares the title never stands in for an unconfirmed send")
    func olderSameTitledSubmissionDoesNotSuppressTheNewOne() async throws {
        // (a) The list was read before the send: the submissions it held cannot
        // be what the send created — even when the device clock is behind the
        // server's (the older row's createdAt is after the send time here).
        let skewed = Self.olderSameTitled(createdAt: "2026-09-26T12:30:00.000Z")
        let (client, host) = ApplyRouteStub.client([
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, skewed)],
            "POST /book/me/books/b1/chapters/2/scenarios": [.offline, .json(200, Self.newSubmission)],
        ])
        let model = filledModel(client)
        await model.refresh()
        await model.submitScenario()
        #expect(model.submitState == .mayHaveBeenSubmitted)
        await model.submitScenario()
        guard case .accepted(let accepted) = model.submitState else {
            Issue.record("Expected the new submission to be sent and accepted, got \(model.submitState)")
            return
        }
        #expect(accepted.id == "s-9", "the older same-titled submission stood in for the new draft")
        #expect(ApplyRouteStub.requests(host: host).filter { $0.method == "POST" }.count == 2)

        // (b) No list was read before the send: one created before the send is not its.
        let older = Self.olderSameTitled(createdAt: "2026-09-19T08:00:00.000Z")
        let (client2, host2) = ApplyRouteStub.client([
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, older)],
            "POST /book/me/books/b1/chapters/2/scenarios": [.offline, .json(200, Self.newSubmission)],
        ])
        let model2 = filledModel(client2)
        await model2.submitScenario()
        await model2.submitScenario()
        guard case .accepted(let accepted2) = model2.submitState else {
            Issue.record("Expected the new submission to be sent and accepted, got \(model2.submitState)")
            return
        }
        #expect(accepted2.id == "s-9")
        #expect(ApplyRouteStub.requests(host: host2).filter { $0.method == "POST" }.count == 2)

        // (c) The list was read before the send, and afterwards it lists a new
        // same-titled submission: that one is the send's, nothing is resent.
        let both = #"""
        {"approvedScenarios":[],"mySubmissions":[{"submissionId":"s-9","title":"Coffee page",
          "scenario":"Maya pours coffee every morning and reads one page.","whatToDo":"Read a page while the coffee brews.",
          "whyItMatters":"It anchors a new habit to an old one.","scope":"personal","status":"pending",
          "createdAt":"2026-09-26T12:00:00.000Z","reviewedAt":null,"reviewNotes":null},
         {"submissionId":"s-1","title":"Coffee page","scenario":"Sam drinks coffee at noon and skims a chapter summary.",
          "whatToDo":"Skim one summary.","whyItMatters":"It keeps the book in mind.","scope":"work","status":"approved",
          "createdAt":"2026-09-19T08:00:00.000Z","reviewedAt":null,"reviewNotes":null}],"points":140}
        """#
        let (client3, host3) = ApplyRouteStub.client([
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, older), .json(200, both)],
            "POST /book/me/books/b1/chapters/2/scenarios": [.offline],
        ])
        let model3 = filledModel(client3)
        await model3.refresh()
        await model3.submitScenario()
        await model3.submitScenario()
        if case .accepted(let found) = model3.submitState { #expect(found.id == "s-9") } else {
            Issue.record("Expected the listed new submission, got \(model3.submitState)")
        }
        #expect(ApplyRouteStub.requests(host: host3).filter { $0.method == "POST" }.count == 1)
    }
}
