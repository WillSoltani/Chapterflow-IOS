import Testing
import Foundation
import SwiftUI
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// W6-HONEST-SURFACES, red-team target D (V2-10): once the commitment or
// scenario sheet the Apply sheet launched has closed, the Apply sheet says what
// that submit came to, from state the two models expose.
//
// Behavioural: each case drives a real submit through the production
// `APIClient` (`ApplyRouteStub`, deployed shapes as in ApplySurfaceHTTPTests:
// `me/commitments/route.ts:21-97`, the scenarios route `:148-441`), then reads
// the text the REAL `ChapterApplySheet.body` builds for that model. Removing the
// result line from the sheet's body turns these red; a helper the body does not
// call would pin nothing.
@Suite("ChapterApplySheet — submit results (V2-10)")
@MainActor
struct ChapterApplySubmitResultTests {

    private static let commitmentsPath = "GET /book/me/commitments"
    private static let createPath = "POST /book/me/commitments"
    private static let scenariosPath = "GET /book/me/books/b1/chapters/2/scenarios"
    private static let submitPath = "POST /book/me/books/b1/chapters/2/scenarios"

    private static let commitment = #"""
    {"userId":"u-1","commitmentId":"c-1","bookId":"b1","chapterNumber":2,"ifThenPlan":"If I pour coffee, then I read one page.",
     "commitDate":"2026-09-20T08:00:00.000Z","followUpDate":"2099-09-23T08:00:00.000Z","followUpDays":3,"status":"active",
     "followThroughReflection":null,"followThroughSubmittedAt":null,"ipAwarded":0,"notificationSentAt":null,
     "createdAt":"2026-09-20T08:00:00.000Z","updatedAt":"2026-09-20T08:00:00.000Z"}
    """#
    private static let submission = #"""
    {"submission":{"submissionId":"s-9","title":"Coffee page","scenario":"Maya pours coffee every morning and reads one page.",
     "whatToDo":"Read a page while the coffee brews.","whyItMatters":"It anchors a new habit to an old one.","scope":"personal",
     "status":"pending","createdAt":"2026-09-26T12:00:00.000Z"},"points":140}
    """#
    private static let noSubmissions = #"{"approvedScenarios":[],"mySubmissions":[],"points":140}"#

    @Test("the Apply sheet shows each submit's result")
    func applySheetShowsEachSubmitsResult() async throws {
        let commitmentCases: [(StubAnswer, String)] = [
            (.json(201, #"{"commitment":\#(Self.commitment),"created":true}"#), "Commitment saved."),
            (.json(201, #"{"commitment":{"unexpected":true}}"#),
             "Commitment saved. Its details couldn't be read; your list shows the server's copy."),
            (.error(500, "internal", "Something went wrong"),
             "Your commitment may have been saved. Refresh to check before you save it again."),
            (.offline, "Commitment not saved — you're offline."),
            (.error(409, "commitment_exists", "exists"),
             "Commitment not saved. You already have an active commitment for this chapter."),
        ]
        let scenarioCases: [(StubAnswer, String)] = [
            (.json(200, Self.submission), "Scenario submitted."),
            (.offline, "Your scenario may have been submitted. Check your scenarios before you send it again."),
            (.error(429, "submission_limit", "Daily limit reached"), "Scenario not submitted. "),
        ]
        let results = commitmentCases.map(\.1) + scenarioCases.map(\.1)
        func isResult(_ line: String) -> Bool { results.contains { line.hasPrefix($0) } }

        // Nothing sent yet: no result line.
        #expect(!Self.drawnText(sheetModel([:])).contains(where: isResult))

        // Commitment: saved / saved with an unreadable body / may have been saved / not saved.
        for (answer, expected) in commitmentCases {
            let model = sheetModel([Self.createPath: [answer]])
            _ = await model.commitments.create(Self.draft(chapter: 2))
            let drawn = Self.drawnText(model).filter(isResult)
            #expect(drawn == [expected], "expected '\(expected)', drew \(drawn)")
        }

        // A create for another chapter is not this sheet's result.
        let other = sheetModel([Self.createPath: [commitmentCases[0].0]])
        _ = await other.commitments.create(Self.draft(chapter: 3))
        #expect(!Self.drawnText(other).contains(where: isResult))

        // Scenario: submitted / may have been submitted / not submitted.
        for (answer, expected) in scenarioCases {
            let model = sheetModel([Self.submitPath: [answer]])
            Self.fill(model.scenarios)
            await model.scenarios.submitScenario()
            let drawn = Self.drawnText(model).filter(isResult)
            #expect(drawn.count == 1 && drawn.first?.hasPrefix(expected) == true, "expected '\(expected)', drew \(drawn)")
        }
    }

    // MARK: - Helpers

    private func sheetModel(_ routes: [String: [StubAnswer]]) -> ChapterApplyModel {
        var table: [String: [StubAnswer]] = [
            Self.commitmentsPath: [.json(200, #"{"commitments":[]}"#)],
            Self.scenariosPath: [.json(200, Self.noSubmissions)],
        ]
        table.merge(routes) { _, new in new }
        let (client, _) = ApplyRouteStub.client(table)
        let hub = ChapterApplyHub(
            scenarioRepository: ScenarioRepository(apiClient: client),
            commitments: CommitmentsModel(repository: CommitmentRepository(apiClient: client))
        )
        return hub.model(bookId: "b1", chapterNumber: 2)
    }

    private static func draft(chapter: Int) -> CommitmentDraft {
        CommitmentDraft(bookId: "b1", chapterNumber: chapter, trigger: "I pour coffee", action: "I read one page")
    }

    private static func fill(_ scenarios: ScenariosModel) {
        scenarios.title = "Coffee page"
        scenarios.scenario = "Maya pours coffee every morning and reads one page."
        scenarios.whatToDo = "Read a page while the coffee brews."
        scenarios.whyItMatters = "It anchors a new habit to an old one."
        scenarios.selectedScope = .personal
    }

    /// Every `Text` the sheet's body builds for `model`, verbatim or by key.
    private static func drawnText(_ model: ChapterApplyModel) -> [String] {
        texts(in: ChapterApplySheet(model: model).body)
    }

    private static func texts(in value: Any, depth: Int = 0) -> [String] {
        guard depth < 60 else { return [] }
        if let text = value as? Text {
            guard let storage = Mirror(reflecting: text).descendant("storage"),
                  let payload = Mirror(reflecting: storage).children.first else { return [] }
            if let verbatim = payload.value as? String { return [verbatim] }
            if let key = Mirror(reflecting: payload.value).descendant("key", "key") as? String { return [key] }
            return []
        }
        return Mirror(reflecting: value).children.flatMap { texts(in: $0.value, depth: depth + 1) }
    }
}
