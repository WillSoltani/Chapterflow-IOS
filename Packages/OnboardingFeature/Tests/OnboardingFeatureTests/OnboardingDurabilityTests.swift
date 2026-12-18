import Testing
import Foundation
import CoreKit
import Persistence
import Networking
@testable import OnboardingFeature

// MARK: - Recoverable onboarding truth (WP-ONB-02 / CF-046)

/// Durability, resume, honesty, and account-isolation coverage for onboarding.
///
/// The wire fixtures are transcribed from the deployed backend routes
/// `GET/PATCH /book/me/onboarding/progress` and `POST /book/me/onboarding/complete`
/// (backend source inspected read-only at `~/cf-wt/backend-ref`, no network used).
/// Two facts from that source drive this suite: the GET route **never 404s**, and
/// the `progress` blob it returns is the merged echo of the client's own PATCH
/// bodies — so it carries no `completed` field. Completion truth is the sibling
/// top-level `onboardingCompleted` flag.
@Suite("Onboarding durability")
@MainActor
struct OnboardingDurabilityTests {

    // MARK: - first use

    @Test("first use: no draft and no server record starts at welcome")
    func firstUseStartsAtWelcome() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let model = makeOnboardingModel(account, repository: MockOnboardingRepository())
        await model.loadProgress()
        #expect(model.currentStep == .welcome)
        #expect(account.preferences.onboardingCompleted == false)
    }

    // MARK: - relaunch / background / interruption

    @Test("relaunch after an offline step resumes the step and every answer")
    func interruptedRunResumes() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let repo1 = MockOnboardingRepository()
        await repo1.setSaveShouldThrow(AppError.offline)
        let first = makeOnboardingModel(account, repository: repo1)
        first.currentStep = .readingPrefs
        first.chapterOrder = .scenariosFirst
        first.readingTone = .competitive
        await first.advance()

        // Relaunch: fresh model over the same account-scoped stores, still offline.
        let repo2 = MockOnboardingRepository()
        await repo2.setFetchShouldThrow(AppError.offline)
        let second = makeOnboardingModel(account, repository: repo2)
        await second.loadProgress()

        #expect(second.currentStep == .dailyGoal)
        #expect(second.chapterOrder == .scenariosFirst)
        #expect(second.readingTone == .competitive)
    }

    @Test("a mid-flow answer survives a kill before any successful server write")
    func chapterOrderSurvivesWithoutServer() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let repo = MockOnboardingRepository()
        await repo.setSaveShouldThrow(AppError.offline)
        let first = makeOnboardingModel(account, repository: repo)
        first.currentStep = .interests
        first.selectedInterestIds = ["science"]
        first.chapterOrder = .scenariosFirst
        await first.advance()

        let resumed = makeOnboardingModel(account, repository: MockOnboardingRepository())
        #expect(resumed.chapterOrder == .scenariosFirst)
        #expect(resumed.selectedInterestIds == ["science"])
    }

    @Test("an interrupted run never marks itself complete")
    func interruptedRunDoesNotFalseComplete() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let repo = MockOnboardingRepository()
        await repo.setSaveShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: repo)
        model.currentStep = .dailyGoal
        await model.advance()

        #expect(account.preferences.onboardingCompleted == false)
        #expect(model.hasQueuedCompletion == false)
    }

    // MARK: - a returning user is never re-onboarded

    @Test("server-proven completion closes the flow and clears the draft")
    func serverCompletionClosesFlow() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let started = makeOnboardingModel(account, repository: MockOnboardingRepository())
        started.currentStep = .interests
        await started.advance()
        #expect(account.draftStore.load() != nil)

        let returning = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(stubbedCompleted: true)
        )
        await returning.loadProgress()

        #expect(account.preferences.onboardingCompleted == true)
        #expect(account.draftStore.load() == nil)
    }

    @Test("an unreachable server never re-onboards an already-completed user")
    func offlineDoesNotRevokeCompletion() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences
        prefs.onboardingCompleted = true

        let repo = MockOnboardingRepository()
        await repo.setFetchShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: repo, preferences: prefs)
        await model.loadProgress()

        #expect(prefs.onboardingCompleted == true)
    }

    // MARK: - authentication expiry

    @Test("authentication expiry leaves completion and the draft untouched")
    func authExpiryIsNotAVerdict() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let seed = makeOnboardingModel(account, repository: MockOnboardingRepository())
        seed.currentStep = .interests
        seed.selectedInterestIds = ["history"]
        await seed.advance()

        let repo = MockOnboardingRepository()
        await repo.setFetchShouldThrow(AppError.reauthRequired)
        let model = makeOnboardingModel(account, repository: repo)
        await model.loadProgress()

        #expect(model.currentStep == .readingPrefs)
        #expect(model.selectedInterestIds == ["history"])
        #expect(account.preferences.onboardingCompleted == false)
    }

    // MARK: - error, retry, offline, and no dead end

    @Test("completion failure surfaces a retryable state and never a false success")
    func completionFailureIsHonest() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let repo = MockOnboardingRepository()
        await repo.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: repo, preferences: prefs)
        model.currentStep = .notifications
        await model.advance()

        #expect(prefs.onboardingCompleted == false)
        #expect(model.completionState == .failed(UserFacingError(category: .connection)))
        #expect(model.completionState.inlineState?.kind == .offline)
        #expect(model.isLoading == false)
    }

    @Test("a failed completion is durably queued, so the user is not trapped")
    func failedCompletionIsQueuedAndEscapable() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let repo = MockOnboardingRepository()
        await repo.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: repo, preferences: prefs)
        model.currentStep = .notifications
        await model.skip()

        #expect(model.hasQueuedCompletion)
        #expect(account.draftStore.load()?.completionPending == true)

        await model.continueWithQueuedCompletion()
        #expect(prefs.onboardingCompleted == true)
        #expect(model.completionState == .queued)
        // The owed write is still owed: nothing was faked as confirmed.
        #expect(account.draftStore.load()?.completionPending == true)
    }

    @Test("retry after a failure completes and clears the queued record")
    func retrySucceeds() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let repo = MockOnboardingRepository()
        await repo.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: repo, preferences: prefs)
        model.currentStep = .notifications
        await model.advance()
        #expect(prefs.onboardingCompleted == false)

        await repo.setCompleteShouldThrow(nil)
        await model.retryCompletion()

        #expect(prefs.onboardingCompleted == true)
        #expect(model.completionState == .idle)
        #expect(model.hasQueuedCompletion == false)
        #expect(account.draftStore.load() == nil)
    }

    @Test("a queued completion is replayed on the next launch")
    func queuedCompletionIsReplayed() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let repo = MockOnboardingRepository()
        await repo.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: repo, preferences: prefs)
        model.currentStep = .notifications
        model.selectedInterestIds = ["business"]
        model.dailyGoalMinutes = 30
        await model.advance()
        await model.continueWithQueuedCompletion()

        // Next launch, network restored.
        let onlineRepo = MockOnboardingRepository()
        let sync = OnboardingPendingCompletionSync(
            repository: onlineRepo,
            draftStore: account.draftStore,
            preferences: prefs
        )
        let flushed = await sync.flush()

        #expect(flushed)
        #expect(account.draftStore.load() == nil)
        let bodies = await onlineRepo.completeBodies
        #expect(bodies.count == 1)
        #expect(bodies.first?.interests == ["business"])
        #expect(bodies.first?.dailyGoal == 30)
    }

    @Test("a failed replay keeps the queued record for the next attempt")
    func failedReplayKeepsRecord() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let repo = MockOnboardingRepository()
        await repo.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: repo, preferences: prefs)
        model.currentStep = .notifications
        await model.advance()

        let sync = OnboardingPendingCompletionSync(
            repository: repo,
            draftStore: account.draftStore,
            preferences: prefs
        )
        let flushed = await sync.flush()
        #expect(flushed == false)
        #expect(account.draftStore.load()?.completionPending == true)
    }

    @Test("nothing is sent when no completion is queued")
    func flushIsANoOpWithoutAQueuedRecord() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        let sync = OnboardingPendingCompletionSync(
            repository: repo,
            draftStore: account.draftStore,
            preferences: account.preferences
        )
        let flushed = await sync.flush()
        #expect(flushed == false)
        let bodies = await repo.completeBodies
        #expect(bodies.isEmpty)
    }

    // MARK: - repeated action

    @Test("repeated taps during a completion write send exactly one request")
    func repeatedTapsAreIdempotent() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        let model = makeOnboardingModel(account, repository: repo)
        model.currentStep = .notifications

        async let first: Void = model.advance()
        async let second: Void = model.advance()
        async let third: Void = model.skip()
        _ = await (first, second, third)

        let bodies = await repo.completeBodies
        #expect(bodies.count == 1)
    }

    // MARK: - cancellation

    @Test("a cancelled session neither completes nor loses the durable draft")
    func cancellationCommitsNothing() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences
        let permit = SessionWorkPermit()

        let model = OnboardingModel(
            preferences: prefs,
            repository: MockOnboardingRepository(),
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: permit,
            requestNotificationAuthorization: { true }
        )
        model.currentStep = .notifications
        permit.invalidate()
        await model.advance()

        #expect(prefs.onboardingCompleted == false)
        #expect(model.completionState == .idle)
    }

    // MARK: - account A → sign out → B

    @Test("account B onboards from scratch and inherits none of A's answers")
    func accountsAreIsolated() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let accountA = env.account("a")
        let accountB = env.account("b")

        let modelA = makeOnboardingModel(accountA, repository: MockOnboardingRepository())
        modelA.currentStep = .interests
        modelA.selectedInterestIds = ["philosophy"]
        modelA.chapterOrder = .scenariosFirst
        await modelA.advance()
        await modelA.skip()
        #expect(accountA.preferences.onboardingCompleted == true)

        let modelB = makeOnboardingModel(accountB, repository: MockOnboardingRepository())
        await modelB.loadProgress()

        #expect(modelB.currentStep == .welcome)
        #expect(modelB.selectedInterestIds.isEmpty)
        #expect(modelB.chapterOrder == .summaryFirst)
        #expect(accountB.preferences.onboardingCompleted == false)
        #expect(accountB.draftStore.load() == nil)

        // A returning still sees completion.
        #expect(accountA.preferences.onboardingCompleted == true)
    }

    @Test("guest answers stay in the guest namespace and never leak into an account")
    func guestStateIsSeparate() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let guest = env.guest()
        let account = env.account("a")

        let guestModel = makeOnboardingModel(guest, repository: MockOnboardingRepository())
        guestModel.currentStep = .interests
        guestModel.selectedInterestIds = ["health"]
        await guestModel.advance()

        let accountModel = makeOnboardingModel(account, repository: MockOnboardingRepository())
        #expect(accountModel.selectedInterestIds.isEmpty)
        #expect(guest.draftStore.load()?.interestIds == ["health"])
    }

    // MARK: - cache is stale, partial, corrupt, or from an unsupported schema

    @Test("a corrupt draft is ignored rather than half-applied")
    func corruptDraftIsIgnored() {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        env.defaults.set(Data("not json".utf8), forKey: "account.a.onboarding.draft")

        #expect(account.draftStore.load() == nil)
        let model = makeOnboardingModel(account, repository: MockOnboardingRepository())
        #expect(model.currentStep == .welcome)
    }

    @Test("a draft from an unsupported schema version is ignored")
    func unsupportedSchemaIsIgnored() throws {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let store = KeyValueStore(defaults: env.defaults, keyPrefix: "account.a.")
        try store.set(
            OnboardingDraft(
                schemaVersion: OnboardingDraft.currentSchemaVersion + 1,
                step: .dailyGoal,
                interestIds: ["business"],
                chapterOrder: .scenariosFirst,
                readingTone: "gentle",
                dailyGoalMinutes: 30,
                reminderHour: 6,
                reminderMinute: 15
            ),
            forKey: OnboardingDraftStore.storageKey
        )

        #expect(account.draftStore.load() == nil)
        let model = makeOnboardingModel(account, repository: MockOnboardingRepository())
        #expect(model.currentStep == .welcome)
        #expect(model.chapterOrder == .summaryFirst)
    }

    @Test("a v1 draft written before the schema bump still resumes the run")
    func previousSchemaVersionMigratesForward() {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        // Exactly the bytes a v1 build wrote: no `notificationsAuthorized` key.
        let v1 = Data("""
        {
          "schemaVersion": 1,
          "step": "dailyGoal",
          "interestIds": ["business"],
          "chapterOrder": "scenarios_first",
          "readingTone": "gentle",
          "dailyGoalMinutes": 30,
          "reminderHour": 6,
          "reminderMinute": 15,
          "completionPending": false
        }
        """.utf8)
        env.defaults.set(v1, forKey: "account.a.onboarding.draft")

        let draft = account.draftStore.load()
        #expect(draft?.step == .dailyGoal)
        #expect(draft?.chapterOrder == .scenariosFirst)
        // The older writer recorded no decision — that is unknown, not "declined".
        #expect(draft?.notificationsAuthorized == nil)

        let model = makeOnboardingModel(account, repository: MockOnboardingRepository())
        #expect(model.currentStep == .dailyGoal)
        #expect(model.dailyGoalMinutes == 30)
        #expect(model.notificationsAuthorized == nil)
    }

    @Test("the notification decision is durable across a relaunch")
    func notificationDecisionSurvivesRelaunch() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let first = makeOnboardingModel(
            account,
            repository: offline,
            notificationsGranted: false
        )
        first.currentStep = .notifications
        await first.requestNotificationsAndAdvance()
        #expect(account.draftStore.load()?.notificationsAuthorized == false)

        let resumed = makeOnboardingModel(account, repository: MockOnboardingRepository())
        #expect(resumed.notificationsAuthorized == false)
    }

    @Test("a local draft is not rewound by an older server snapshot")
    func localDraftWinsOverStaleServerSnapshot() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let seed = makeOnboardingModel(account, repository: MockOnboardingRepository())
        seed.currentStep = .dailyGoal
        seed.dailyGoalMinutes = 30
        await seed.advance()

        let stale = OnboardingServerProgress(step: "interests", dailyGoal: 10)
        let model = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(stubbedProgress: stale)
        )
        await model.loadProgress()

        #expect(model.currentStep == .notifications)
        #expect(model.dailyGoalMinutes == 30)
    }

    @Test("another device's further progress moves the run forward, never back")
    func remoteStepMovesForwardOnly() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let seed = makeOnboardingModel(account, repository: MockOnboardingRepository())
        seed.currentStep = .welcome
        seed.selectedInterestIds = ["science"]
        await seed.advance()   // durable draft now at .interests

        let ahead = OnboardingServerProgress(step: "dailyGoal", interests: ["business"])
        let model = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(stubbedProgress: ahead)
        )
        await model.loadProgress()

        #expect(model.currentStep == .dailyGoal)
        // This device's own answers still stand; only the position moved.
        #expect(model.selectedInterestIds == ["science"])
    }

    @Test("a device with no draft seeds itself from the server snapshot")
    func serverSeedsAFreshDevice() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let progress = OnboardingServerProgress(
            step: "dailyGoal",
            interests: ["science"],
            chapterOrder: "scenarios_first",
            tone: "gentle",
            dailyGoal: 20,
            reminderHour: 7,
            reminderMinute: 45
        )
        let model = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(stubbedProgress: progress)
        )
        await model.loadProgress()

        #expect(model.currentStep == .dailyGoal)
        #expect(model.chapterOrder == .scenariosFirst)
        // The seeded snapshot is itself made durable for the next relaunch.
        #expect(account.draftStore.load()?.chapterOrder == .scenariosFirst)
    }

    @Test("out-of-range server reminder components are rejected, not stored")
    func invalidReminderComponentsRejected() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let progress = OnboardingServerProgress(
            step: "dailyGoal",
            reminderHour: 99,
            reminderMinute: -4
        )
        let model = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(stubbedProgress: progress)
        )
        await model.loadProgress()

        #expect(model.reminderHour == 20)
        #expect(model.reminderMinute == 0)
    }

}
