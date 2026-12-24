import Foundation
import Testing
import CoreKit
import Networking
import Persistence
@testable import OnboardingFeature

// MARK: - Back on the answering steps (CR2-08)

/// A repository whose progress PATCH stays in flight until released, so a test
/// can press Back while a write is pending. Built with a `remote`, its
/// `fetchRemoteState()` is held the same way until ``releaseFetch()``.
actor HeldProgressRepository: OnboardingRepository {
    private(set) var saved: [OnboardingProgressBody] = []
    private(set) var fetchCount = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let heldRemote: OnboardingRemoteState?
    private var fetchReleased = false
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    init(remote: OnboardingRemoteState? = nil) {
        heldRemote = remote
    }

    /// Answers every held PATCH, and every later one at once.
    func release() {
        released = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    /// Answers only the oldest held PATCH; later ones stay held.
    func releaseOne() {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }

    /// Answers the held `fetchRemoteState()` with the `remote` given at init.
    func releaseFetch() {
        fetchReleased = true
        fetchWaiters.forEach { $0.resume() }
        fetchWaiters = []
    }

    /// Yields until `count` PATCHes have started; fails rather than hangs.
    /// Polls on the main actor, which the package's tests share: a sibling that
    /// holds it then costs one check, not the whole budget.
    @MainActor func waitForSave(count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<2_000 {
            if await saved.count >= count { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await saved.count >= count, "the PATCH never started", sourceLocation: sourceLocation)
    }

    func fetchRemoteState() async throws -> OnboardingRemoteState {
        fetchCount += 1
        guard let heldRemote else { return .unknown }
        if !fetchReleased {
            await withCheckedContinuation { fetchWaiters.append($0) }
        }
        return heldRemote
    }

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

/// Set by a test task when its call returns.
@MainActor
final class ReturnFlag {
    var value = false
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

    @Test("a second Continue while the PATCH is in flight starts no second write, so a later Back is kept")
    func secondContinueDuringTheWriteCannotUndoALaterBack() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("held-twice")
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

        // Continue, and while its PATCH is pending, Continue again (a second
        // tap, or VoiceOver activating the button under the loading overlay).
        let first = Task { await model.advance() }
        try await repo.waitForSave(count: 1)
        let secondReturned = ReturnFlag()
        let second = Task { await model.advance(); secondReturned.value = true }
        for _ in 0..<2_000 {
            if secondReturned.value { break }
            if await repo.saved.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await repo.saved.count == 1, "a second progress PATCH started while the first was in flight")
        #expect(model.currentStep == .interests)

        // The first PATCH lands where it was going.
        await repo.releaseOne()
        await first.value
        #expect(model.currentStep == .readingPrefs)

        // Back now acts only if no write is still outstanding, and nothing
        // answered after it may move the step again.
        let backTaken = model.goBack()
        await repo.release()
        await second.value
        #expect(backTaken, "Back must be available once the only PATCH is answered")
        #expect(model.currentStep == .interests, "a write that started before Back moved the step after it")
        #expect(account.draftStore.load()?.step == .interests, "a write that started before Back rewrote the draft after it")
        #expect(await repo.saved.count == 1)
    }

    @Test("Back is refused while the server reconcile is in flight, so the reconcile cannot undo it")
    func backIsRefusedDuringTheReconcile() async throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("held-reconcile-back")

        // A run that reached the daily goal on this device, terms confirmed.
        let walk = makeOnboardingModel(account, repository: MockOnboardingRepository())
        await walk.advance()
        walk.selectedInterestIds = ["history"]
        await walk.advance()
        await walk.advance()
        #expect(walk.currentStep == .dailyGoal)

        // Relaunch: the server also holds the daily goal, and its answer is slow.
        let remote = OnboardingRemoteState(
            isCompleted: false,
            progress: OnboardingServerProgress(
                step: "dailyGoal", completed: false, interests: ["history"], chapterOrder: nil,
                tone: nil, dailyGoal: nil, reminderHour: nil, reminderMinute: nil
            )
        )
        let repo = HeldProgressRepository(remote: remote)
        let model = OnboardingModel(
            preferences: account.preferences,
            repository: repo,
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: SessionWorkPermit()
        )
        #expect(model.currentStep == .dailyGoal)
        #expect(model.termsGate == .confirmed)

        let loading = Task { await model.loadProgress() }
        for _ in 0..<2_000 {
            if await repo.fetchCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await repo.fetchCount >= 1, "the reconcile never started")
        #expect(model.isLoading)
        #expect(!model.isWritingProgress, "precondition: only the reconcile is in flight")
        #expect(!model.canGoBack, "Back must be unavailable while the reconcile is in flight")
        let backTaken = model.goBack()

        // The reconcile moves the step forward to the server's step; a Back
        // taken during it would be silently undone.
        await repo.releaseFetch()
        await loading.value
        #expect(!backTaken, "Back acted while the reconcile was in flight")
        #expect(model.currentStep == .dailyGoal)
        #expect(account.draftStore.load()?.step == .dailyGoal)

        // Once the reconcile is answered, Back acts and stays.
        #expect(!model.isLoading)
        #expect(model.goBack())
        #expect(model.currentStep == .readingPrefs)
        #expect(account.draftStore.load()?.step == .readingPrefs)
        #expect(await repo.saved.isEmpty, "Back sent a request")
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
