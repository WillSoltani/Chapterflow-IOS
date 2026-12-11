import Testing
import Foundation
import SwiftUI
import os
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// W8-IOS-SERVER-PARITY, red-team targets I and J (V8-04, V8-05): the shared
// points award helper answers 503 `points_award_contended` AFTER the route has
// saved the user's work. Wire facts, backend `220cc8ae` (read only):
//  - app/app/api/book/_lib/flow-points-award-core.ts:9 (`AWARD_TX_MAX_ATTEMPTS = 4`),
//    :42-48 (`awardContendedError`: 503 `points_award_contended`, "We couldn't
//    record your Insight Points just now. Please try again."), :67 (thrown once
//    the four attempts are spent).
//  - app/app/api/book/me/books/[bookId]/chapters/[chapterNumber]/scenarios/route.ts:315-335
//    (the auto-approved path writes the submission, the approved scenario and the
//    lookup) BEFORE :339-345 (`awardFlowPoints`): the 503 arrives with the
//    submission saved.
//  - app/app/api/book/me/commitments/[commitmentId]/route.ts:108-117 (`updateCommitmentStatus`
//    writes `completed`) BEFORE :126-135 (`awardFlowPoints`); :52-53 a second PATCH
//    answers 400 `not_active`.
// Every answer goes through the production `APIClient` and `ErrorEnvelope`
// (`ApplyRouteStub`, ApplySurfaceHTTPTests.swift): the 503 reaches the models as
// `.server(code: "points_award_contended", …, refusal: nil)`.

private let contended = StubAnswer.error(
    503, "points_award_contended", "We couldn't record your Insight Points just now. Please try again."
)

// MARK: - V8-04: scenario submit

@Suite("Points award contention — scenario submit (V8-04)")
@MainActor
struct PointsAwardContendedScenarioTests {

    private static let submitPath = "POST /book/me/books/b1/chapters/2/scenarios"
    private static let listPath = "GET /book/me/books/b1/chapters/2/scenarios"
    private static let listed = #"""
    {"approvedScenarios":[],
     "mySubmissions":[{"submissionId":"s-9","title":"Coffee page","scenario":"Maya pours coffee every morning and reads one page.",
       "whatToDo":"Read a page while the coffee brews.","whyItMatters":"It anchors a new habit to an old one.","scope":"personal",
       "status":"approved","createdAt":"2026-09-26T12:00:00.000Z","reviewedAt":null,"reviewNotes":null}],"points":140}
    """#
    private static let empty = #"{"approvedScenarios":[],"mySubmissions":[],"points":140}"#
    private static let submission = #"""
    {"submission":{"submissionId":"s-10","title":"Coffee page","scenario":"Maya pours coffee every morning and reads one page.",
     "whatToDo":"Read a page while the coffee brews.","whyItMatters":"It anchors a new habit to an old one.","scope":"personal",
     "status":"pending","createdAt":"2026-09-26T12:00:00.000Z"},"points":140}
    """#
    /// One minute before `s-9` was created: a send at this time can have created it.
    private static let sendTime = ISO8601DateFormatter().date(from: "2026-09-26T11:59:00Z")!

    private func filledModel(_ client: APIClient) -> ScenariosModel {
        let sendTime = Self.sendTime
        let model = ScenariosModel(
            repository: ScenarioRepository.withSubmissionGatesOpen(apiClient: client),
            bookId: "b1", chapterNumber: 2, now: { sendTime }
        )
        model.title = "Coffee page"
        model.scenario = "Maya pours coffee every morning and reads one page."
        model.whatToDo = "Read a page while the coffee brews."
        model.whyItMatters = "It anchors a new habit to an old one."
        model.selectedScope = .personal
        return model
    }

    @Test("a contended submit may have been submitted, and the server list is read before any resend")
    func contendedSubmitIsCheckedBeforeAnyResend() async throws {
        // The POST answers the 503 after saving (route.ts:315-345); the list holds it.
        let (client, host) = ApplyRouteStub.client([
            Self.submitPath: [contended],
            Self.listPath: [.json(200, Self.listed)],
        ])
        let model = filledModel(client)
        await model.submitScenario()
        #expect(model.submitState == .mayHaveBeenSubmitted)
        #expect(model.title == "Coffee page") // the draft is kept
        #expect(model.submitError
            == "We couldn't confirm your scenario was submitted. Check your scenarios before you send it again.")
        // The next submit reads the list first, finds the saved submission and sends nothing.
        await model.submitScenario()
        if case .accepted(let found) = model.submitState { #expect(found.id == "s-9") } else {
            Issue.record("Expected the listed submission, got \(model.submitState)")
        }
        let requests = ApplyRouteStub.requests(host: host).map(\.method)
        #expect(requests.filter { $0 == "POST" }.count == 1, "a second POST was sent: \(requests)")
        #expect(requests.prefix(2) == ["POST", "GET"], "\(requests)")

        // The 503 arrived before anything was saved: the list does not hold it,
        // so exactly one more POST goes out, after the GET.
        let (client2, host2) = ApplyRouteStub.client([
            Self.submitPath: [contended, .json(200, Self.submission)],
            Self.listPath: [.json(200, Self.empty)],
        ])
        let model2 = filledModel(client2)
        await model2.submitScenario()
        #expect(model2.submitState == .mayHaveBeenSubmitted)
        await model2.submitScenario()
        if case .accepted(let sent) = model2.submitState { #expect(sent.id == "s-10") } else {
            Issue.record("Expected .accepted, got \(model2.submitState)")
        }
        let requests2 = ApplyRouteStub.requests(host: host2).map(\.method)
        #expect(requests2.filter { $0 == "POST" }.count == 2, "\(requests2)")
        #expect(requests2.prefix(3) == ["POST", "GET", "POST"], "\(requests2)")
    }
}

// MARK: - V8-05: commitment follow-up

@Suite("Points award contention — commitment follow-up (V8-05)")
@MainActor
struct PointsAwardContendedCommitmentTests {

    private static let listPath = "GET /book/me/commitments"
    private static let patchPath = "PATCH /book/me/commitments/c-1"
    private static let pointsLine = "Follow-up saved. We couldn't add your Insight Points this time."
    private static let unconfirmedLine =
        "We couldn't confirm your follow-up was saved. Refresh your commitments before trying again."

    static func list(status: String) -> String {
        #"""
        {"commitments":[{"userId":"u-1","commitmentId":"c-1","bookId":"b1","chapterNumber":2,
         "ifThenPlan":"If I pour coffee, then I read one page.","commitDate":"2026-09-20T08:00:00.000Z",
         "followUpDate":"2026-09-23T08:00:00.000Z","followUpDays":3,"status":"\#(status)",
         "followThroughReflection":null,"followThroughSubmittedAt":null,"ipAwarded":0,"notificationSentAt":null,
         "createdAt":"2026-09-20T08:00:00.000Z","updatedAt":"2026-09-20T08:00:00.000Z"}]}
        """#
    }

    /// What one contended follow-up came to, with its model and stub host.
    private struct Run {
        let result: CommitmentWriteResult
        let model: CommitmentsModel
        let host: String
    }

    /// A model whose list was read once (active), then a completing follow-up
    /// whose PATCH answers the 503; the next list read answers `afterPatch`.
    private func followUpAfterContention(afterPatch: StubAnswer) async -> Run {
        let (client, host) = ApplyRouteStub.client([
            Self.listPath: [.json(200, Self.list(status: "active")), afterPatch],
            Self.patchPath: [contended],
        ])
        let model = CommitmentsModel(repository: CommitmentRepository(apiClient: client))
        await model.refresh()
        #expect(model.activeCommitment(bookId: "b1", chapterNumber: 2)?.id == "c-1")
        let result = await model.followUp(
            commitmentId: "c-1", action: .complete, reflection: "I read a page every morning.", outcome: .helped
        )
        return Run(result: result, model: model, host: host)
    }

    @Test("a contended follow-up is shown saved from a fresh read, unconfirmed when the read fails, never 'Not saved'")
    func savedFollowUpIsShownSavedFromAFreshRead() async throws {
        // Completed on the server (route.ts:108-117 wrote it before the award).
        let savedRun = await followUpAfterContention(afterPatch: .json(200, Self.list(status: "completed")))
        let (saved, model, host) = (savedRun.result, savedRun.model, savedRun.host)
        guard case .savedPointsNotAdded(let commitment) = saved else {
            Issue.record("A follow-up the server completed must be saved, got \(saved)")
            return
        }
        #expect(commitment.id == "c-1" && commitment.status == .done)
        #expect(ApplyRouteStub.requests(host: host).map(\.method) == ["GET", "PATCH", "GET"])
        #expect(model.activeCommitment(bookId: "b1", chapterNumber: 2) == nil) // the list is the server's
        let savedText = Self.drawnText(saved, model: model)
        #expect(savedText.contains(Self.pointsLine), "drew \(savedText)")
        #expect(savedText.contains("Done"), "drew \(savedText)")
        #expect(!savedText.contains { $0.contains("Not saved") }, "drew \(savedText)")

        // The fresh read fails: unconfirmed, never "Not saved" (no cache stands in for it).
        for failure in [StubAnswer.offline, .error(500, "internal", "Something went wrong")] {
            let run = await followUpAfterContention(afterPatch: failure)
            let (result, model) = (run.result, run.model)
            #expect(result == .followUpUnconfirmed)
            let text = Self.drawnText(result, model: model)
            #expect(text.contains(Self.unconfirmedLine), "drew \(text)")
            #expect(!text.contains { $0.contains("Not saved") }, "drew \(text)")
        }

        // Still active on a fresh read: not saved.
        let activeRun = await followUpAfterContention(afterPatch: .json(200, Self.list(status: "active")))
        let (notSaved, notSavedModel) = (activeRun.result, activeRun.model)
        #expect(notSaved == .failed(message: "Couldn't save your follow-up."))
        let notSavedText = Self.drawnText(notSaved, model: notSavedModel)
        #expect(notSavedText.contains("Not saved. Couldn't save your follow-up."), "drew \(notSavedText)")
        #expect(!notSavedText.contains(Self.pointsLine))
    }

    @Test("a contended follow-up drops the cached list, announces the change and sends no second PATCH")
    func contendedFollowUpAnnouncesTheChange() async throws {
        let (client, host) = ApplyRouteStub.client([
            Self.listPath: [.json(200, Self.list(status: "active")), .json(200, Self.list(status: "completed"))],
            Self.patchPath: [contended],
        ])
        let repository = CommitmentRepository(apiClient: client)
        _ = try await repository.fetchCommitments()
        let announcements = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: CommitmentRepository.didChangeNotification, object: repository, queue: nil
        ) { _ in announcements.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        do {
            _ = try await repository.followUp(commitmentId: "c-1", action: .complete, reflection: "I read a page.", outcome: .helped)
            Issue.record("A 503 must not be returned as a confirmed follow-up")
        } catch AppError.server(let code, _, _, let refusal) {
            #expect(code == "points_award_contended" && refusal == nil)
        }
        // The session's reminder owner re-reads the server's list and reschedules.
        #expect(announcements.withLock { $0 } == 1)
        // The cached (active) list is dropped: the next read is the server's.
        #expect(await repository.commitments == nil)
        #expect(try await repository.fetchCommitments().value.first?.status == .done)

        // Through the model: exactly one PATCH, never a second one by itself.
        let model = CommitmentsModel(repository: repository)
        _ = await model.followUp(commitmentId: "c-1", action: .complete, reflection: "I read a page.", outcome: .helped)
        #expect(ApplyRouteStub.requests(host: host).filter { $0.method == "PATCH" }.count == 2)
        #expect(announcements.withLock { $0 } == 2)
    }

    // MARK: - Drawing

    /// Every `Text` the reflection sheet's body builds after `result`.
    static func drawnText(_ result: CommitmentWriteResult, model: CommitmentsModel) -> [String] {
        let commitment = Commitment(
            id: "c-1", bookId: "b1", chapterId: "b1-ch02", ifStatement: "If I pour coffee, then I read one page.",
            thenStatement: "", followUpDate: Date(), status: .active, outcome: nil, reflection: nil,
            createdAt: Date(), chapterNumber: 2
        )
        return texts(in: CommitmentReflectionView(commitment: commitment, model: model, showing: result).body)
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
