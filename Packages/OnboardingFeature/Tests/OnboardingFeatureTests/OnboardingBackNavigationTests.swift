import Foundation
import Testing
import CoreKit
import Networking
import Persistence
@testable import OnboardingFeature

// MARK: - Back on the answering steps (CR2-08)

/// A repository whose progress PATCH stays in flight until released, so a test
/// can press Back while a write is pending.
actor HeldProgressRepository: OnboardingRepository {
    private(set) var saved: [OnboardingProgressBody] = []
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func release() {
        released = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    /// Yields until `count` PATCHes have started; fails rather than hangs.
    nonisolated func waitForSave(count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<2_000 {
            if await saved.count >= count { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await saved.count >= count, "the PATCH never started", sourceLocation: sourceLocation)
    }

    func fetchRemoteState() async throws -> OnboardingRemoteState { .unknown }

    func saveProgress(_ body: OnboardingProgressBody) async throws {
        saved.append(body)
        if !released {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    func complete(_ body: OnboardingCompleteBody) async throws {}
    func fetchTermsStatus() async throws -> TermsAcceptanceStatus { TermsStatusFixture.accepted }
    func acceptTerms(_ request: TermsAcceptanceBody) async throws -> TermsAcceptanceStatus { TermsStatusFixture.accepted }
}

/// Red-team targets O and P: Back returns one answering step, keeps every
/// answer, writes the draft at the earlier step, sends nothing, and cannot race
/// a write.
@Suite("Onboarding Back navigation")
@MainActor
struct OnboardingBackNavigationTests {

    /// Everything the repository was asked, as one comparable value.
    private func requests(_ repo: MockOnboardingRepository) async -> [String] {
        let saved = await repo.savedProgressBodies.map { "PATCH \($0.step)" }
        let completed = await repo.completeBodies.map { _ in "POST complete" }
        let terms = await Array(repeating: "GET terms", count: repo.termsStatusRequestCount)
        let accepted = await repo.acceptedTermsRequests.map { _ in "POST terms" }
        return saved + completed + terms + accepted
    }

    // MARK: O

    @Test("Back returns one step and keeps every answer")
    func backReturnsOneStepAndKeepsEveryAnswer() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("back")
        let repo = MockOnboardingRepository()
        let model = makeOnboardingModel(account, repository: repo)

        // Walk forward to the notifications step, answering everything.
        await model.advance()
        #expect(model.currentStep == .interests)
        model.selectedInterestIds = ["psychology", "science"]
        await model.advance()
        model.readingTone = .gentle
        model.chapterOrder = .scenariosFirst
        await model.advance()
        model.dailyGoalMinutes = 30
        model.reminderHour = 7
        model.reminderMinute = 15
        await model.advance()
        #expect(model.currentStep == .notifications)
        #expect(model.termsGate == .confirmed)

        let answers = model.progressBody(step: .notifications)
        let expectedPath: [(OnboardingStep, String)] = [
            (.dailyGoal, "Step 3 of 4"), (.readingPrefs, "Step 2 of 4"), (.interests, "Step 1 of 4"), (.welcome, ""),
        ]
        for (earlier, label) in expectedPath {
            let before = await requests(repo)
            #expect(model.canGoBack)
            #expect(model.goBack(), "Back was refused on its way to \(earlier.rawValue)")
            #expect(model.currentStep == earlier)
            #expect(OnboardingFlowView.progressLabel(for: model.currentStep) == label, "Step N of 4 must follow Back")
            // Every answer is kept, in memory and in the draft written at the
            // earlier step.
            #expect(OnboardingAnswers(model.progressBody(step: earlier)) == OnboardingAnswers(answers))
            let draft = try #require(account.draftStore.load())
            #expect(draft.step == earlier, "the draft must be written at the step Back returned to")
            #expect(Set(draft.interestIds) == ["psychology", "science"])
            #expect(draft.chapterOrder == .scenariosFirst)
            #expect(draft.readingTone == ReadingTone.gentle.rawValue)
            #expect(draft.dailyGoalMinutes == 30)
            #expect(draft.reminderHour == 7 && draft.reminderMinute == 15)
            #expect(await requests(repo) == before, "Back sent a request")
        }

        // No Back on the value props; the agreement stays confirmed, so moving
        // forward again asks nothing.
        #expect(!model.canGoBack)
        #expect(!model.goBack())
        #expect(model.termsGate == .confirmed)
        await model.advance()
        #expect(model.currentStep == .interests)
        #expect(model.selectedInterestIds == ["psychology", "science"])
    }

    @Test("Back is offered only on the four answering steps")
    func backIsOfferedOnlyOnAnsweringSteps() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let model = makeOnboardingModel(env.account("steps"), repository: MockOnboardingRepository())
        for step in OnboardingStep.allCases {
            model.currentStep = step
            let answering: Set<OnboardingStep> = [.interests, .readingPrefs, .dailyGoal, .notifications]
            #expect(model.canGoBack == answering.contains(step), "\(step.rawValue)")
        }
        // The agreement holds the flow: no Back while it is on screen.
        model.currentStep = .interests
        model.termsGate = .awaitingAgreement(try #require(TermsAcceptanceBody(version: "v", documents: [.terms])))
        #expect(!model.canGoBack)
        #expect(!model.goBack())
        #expect(model.currentStep == .interests)
    }

    // MARK: P

    @Test("Back is unavailable while a write is in flight, and a late write cannot undo it")
    func backIsRefusedWhileAWriteIsInFlight() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("held")
        let repo = HeldProgressRepository()
        let model = OnboardingModel(
            preferences: account.preferences,
            repository: repo,
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: SessionWorkPermit()
        )
        await model.advance()
        model.selectedInterestIds = ["history"]

        let advancing = Task { await model.advance() }
        try await repo.waitForSave(count: 1)
        #expect(model.isLoading)
        #expect(!model.canGoBack, "Back must be unavailable while the PATCH is in flight")
        #expect(!model.goBack(), "Back acted while the PATCH was in flight")
        #expect(model.currentStep == .interests)

        await repo.release()
        await advancing.value
        #expect(model.currentStep == .readingPrefs, "the write that started first lands where it was going")
        #expect(account.draftStore.load()?.step == .readingPrefs)

        // Back after the write: one step, and nothing the earlier write does
        // can move it again.
        #expect(model.goBack())
        #expect(model.currentStep == .interests)
        #expect(account.draftStore.load()?.step == .interests)
        #expect(await repo.saved.count == 1, "Back sent a request")

        // A completion that is owed also refuses Back.
        model.currentStep = .notifications
        model.hasQueuedCompletion = true
        #expect(!model.goBack())
    }

    @Test("Back stays refused for the whole write, even after a reconcile clears the loading flag")
    func backStaysRefusedWhenAReconcileEndsDuringTheWrite() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("held-reconcile")
        let repo = HeldProgressRepository()
        let model = OnboardingModel(
            preferences: account.preferences,
            repository: repo,
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: SessionWorkPermit()
        )
        await model.advance()
        model.selectedInterestIds = ["history"]

        let advancing = Task { await model.advance() }
        try await repo.waitForSave(count: 1)
        // The screen's reconcile runs and finishes while the PATCH is pending;
        // it clears the shared loading flag on its way out.
        await model.loadProgress()
        #expect(!model.isLoading, "precondition: the reconcile cleared the shared loading flag")
        #expect(model.isWritingProgress)
        #expect(!model.canGoBack, "Back must stay unavailable while the PATCH is in flight")
        #expect(!model.goBack(), "Back acted while the PATCH was in flight")
        #expect(model.currentStep == .interests)

        await repo.release()
        await advancing.value
        #expect(!model.isWritingProgress)
        #expect(model.currentStep == .readingPrefs, "the write that started first lands where it was going")
        #expect(account.draftStore.load()?.step == .readingPrefs)
        #expect(model.goBack(), "Back is available again once the PATCH is answered")
        #expect(model.currentStep == .interests)
    }

    // MARK: CR2-07 with Back

    @Test("after Back, a failed re-advance withdraws the earlier account claim")
    func failedReAdvanceWithdrawsTheEarlierClaim() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("withdraw")
        let repo = MockOnboardingRepository()
        let model = makeOnboardingModel(account, repository: repo)
        await model.advance()
        model.selectedInterestIds = ["psychology"]
        await model.advance()
        #expect(model.currentStep == .readingPrefs)
        #expect(model.answersConfirmedByAccount, "the first PATCH returned 2xx")

        // Back, then forward again with the same answers; this PATCH fails.
        #expect(model.goBack())
        await repo.setSaveShouldThrow(AppError.offline)
        await model.advance()
        #expect(model.currentStep == .readingPrefs, "a failed PATCH still moves forward")
        #expect(await repo.savedProgressBodies.count == 1)
        #expect(
            !model.answersConfirmedByAccount,
            "the latest PATCH failed: an earlier confirmation must not keep the account claim"
        )
    }
}
