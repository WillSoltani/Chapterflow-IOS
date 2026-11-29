import Testing
import Foundation
import CoreKit
import Persistence
import Networking
@testable import OnboardingFeature

// MARK: - Onboarding contract + preference wiring (WP-ONB-02)

/// Durability, resume, honesty, and account-isolation coverage for onboarding.
///
/// The wire fixtures are transcribed from the deployed backend routes
/// `GET/PATCH /book/me/onboarding/progress` and `POST /book/me/onboarding/complete`
/// (backend source inspected read-only at `~/cf-wt/backend-ref`, no network used).
/// Two facts from that source drive this suite: the GET route **never 404s**, and
/// the `progress` blob it returns is the merged echo of the client's own PATCH
/// bodies — so it carries no `completed` field. Completion truth is the sibling
/// top-level `onboardingCompleted` flag.
@Suite("Onboarding contract and wiring")
@MainActor
struct OnboardingContractAndWiringTests {

    // MARK: Fixtures

    /// `GET /book/me/onboarding/progress` for a user who is mid-flow.
    static let midFlowEnvelope = Data("""
    {
      "onboardingCompleted": false,
      "progress": {
        "step": "dailyGoal",
        "interests": ["business", "psychology"],
        "chapterOrder": "scenarios_first",
        "tone": "competitive",
        "dailyGoal": 20,
        "reminderHour": 7,
        "reminderMinute": 30,
        "updatedAt": "2026-07-28T10:00:00.000Z"
      },
      "preferences": null
    }
    """.utf8)

    /// The same route for a returning user who finished onboarding elsewhere.
    static let completedEnvelope = Data("""
    {
      "onboardingCompleted": true,
      "progress": {
        "step": "notifications",
        "interests": ["business"],
        "updatedAt": "2026-07-28T10:00:00.000Z"
      },
      "preferences": {
        "motivation": "curiosity",
        "interests": ["business"],
        "tone": "direct",
        "dailyGoal": 20,
        "chapterOrder": "summary_first",
        "onboardingCompleted": true
      }
    }
    """.utf8)

    /// A user with nothing stored yet.
    static let emptyEnvelope = Data("""
    {"onboardingCompleted": false, "progress": null, "preferences": null}
    """.utf8)

    // MARK: - Contract: the deployed envelope

    @Test("deployed mid-flow progress envelope decodes without throwing")
    func midFlowEnvelopeDecodes() throws {
        let decoded = try JSONDecoder().decode(
            OnboardingGetProgressResponse.self,
            from: Self.midFlowEnvelope
        )
        #expect(decoded.progress?.step == "dailyGoal")
        #expect(decoded.progress?.chapterOrder == "scenarios_first")
        #expect(decoded.onboardingCompleted == false)
    }

    @Test("deployed completed envelope exposes server-authoritative completion")
    func completedEnvelopeDecodes() throws {
        let decoded = try JSONDecoder().decode(
            OnboardingGetProgressResponse.self,
            from: Self.completedEnvelope
        )
        let state = OnboardingRemoteState(
            isCompleted: decoded.onboardingCompleted,
            progress: decoded.progress
        )
        #expect(state.provesCompletion)
    }

    @Test("empty envelope proves nothing and does not claim completion")
    func emptyEnvelopeProvesNothing() throws {
        let decoded = try JSONDecoder().decode(
            OnboardingGetProgressResponse.self,
            from: Self.emptyEnvelope
        )
        let state = OnboardingRemoteState(
            isCompleted: decoded.onboardingCompleted,
            progress: decoded.progress
        )
        #expect(state.provesCompletion == false)
        #expect(state.progress == nil)
    }

    @Test("an envelope that omits the completion flag decodes as unknown, not false")
    func absentFlagIsUnknown() throws {
        let data = Data(#"{"progress": null}"#.utf8)
        let decoded = try JSONDecoder().decode(OnboardingGetProgressResponse.self, from: data)
        #expect(decoded.onboardingCompleted == nil)
    }

    // MARK: - every collected preference reaches a consumer

    @Test("the reminder time reaches the scheduler seam on confirmed completion")
    func reminderTimeReachesItsConsumer() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = RecordingOnboardingReminderSink()

        let model = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(),
            reminderSink: sink,
            notificationsGranted: true
        )
        model.currentStep = .notifications
        model.reminderHour = 7
        model.reminderMinute = 5
        await model.requestNotificationsAndAdvance()

        #expect(sink.appliedHour == 7)
        #expect(sink.appliedMinute == 5)
        #expect(sink.appliedEnabled == true)
        #expect(sink.applyCount == 1)
    }

    @Test("declining notifications reaches the same seam as an explicit off")
    func decliningNotificationsIsWired() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = RecordingOnboardingReminderSink()

        let model = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(),
            reminderSink: sink
        )
        model.currentStep = .notifications
        await model.skip()

        #expect(sink.appliedEnabled == false)
        #expect(model.notificationsAuthorized == false)
    }

    @Test("a denied OS permission is recorded truthfully, not assumed granted")
    func deniedAuthorizationIsRecorded() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = RecordingOnboardingReminderSink()

        let model = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(),
            reminderSink: sink,
            notificationsGranted: false
        )
        model.currentStep = .notifications
        await model.requestNotificationsAndAdvance()

        #expect(model.notificationsAuthorized == false)
        #expect(sink.appliedEnabled == false)
    }

    @Test("a replay with no recorded notification decision never touches the reminder")
    func replayDoesNotDisableAnExistingReminder() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = RecordingOnboardingReminderSink()

        // Run 1 skips from *before* the notifications step, so the user never
        // answered the reminder question, and finishes offline — a pending
        // record is durably stored carrying no notification decision.
        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let first = makeOnboardingModel(account, repository: offline, reminderSink: sink)
        first.currentStep = .dailyGoal
        await first.skip()
        #expect(first.notificationsAuthorized == nil)
        #expect(sink.applyCount == 0)

        // Run 2 replays it. No notification decision exists, so the seam must
        // stay untouched rather than assert "reminders off" — writing
        // `enabled: false` here would silently switch off a reminder the user
        // had already turned on in Settings.
        let second = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(),
            reminderSink: sink
        )
        await second.loadProgress()

        #expect(account.preferences.onboardingCompleted == true)
        #expect(sink.applyCount == 0)
        #expect(sink.appliedEnabled == nil)
    }

    @Test("leaving with a queued completion still delivers the answer just given")
    func queuedCompletionDeliversTheReminderAnswer() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = RecordingOnboardingReminderSink()

        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(
            account,
            repository: offline,
            reminderSink: sink,
            notificationsGranted: true
        )
        model.currentStep = .notifications
        model.reminderHour = 7
        model.reminderMinute = 5
        await model.requestNotificationsAndAdvance()
        #expect(model.hasQueuedCompletion)

        await model.continueWithQueuedCompletion()

        // The answer is in memory and the sink write is durable-local, so the
        // grant reaches the scheduler now instead of being owed to a replay.
        #expect(sink.appliedHour == 7)
        #expect(sink.appliedMinute == 5)
        #expect(sink.appliedEnabled == true)
        #expect(sink.applyCount == 1)
    }

    @Test("a relaunched replay delivers the notification grant recorded in the draft")
    func replayDeliversTheRecordedGrant() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")

        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let first = makeOnboardingModel(
            account,
            repository: offline,
            notificationsGranted: true
        )
        first.currentStep = .notifications
        first.reminderHour = 7
        first.reminderMinute = 5
        await first.requestNotificationsAndAdvance()

        // Relaunch: a fresh model over the same account-scoped stores. The OS
        // authorization answer is durable in the draft, so the replay can
        // deliver it — the server never carries reminderHour/reminderMinute.
        let sink = RecordingOnboardingReminderSink()
        let second = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(),
            reminderSink: sink
        )
        #expect(second.notificationsAuthorized == true)
        await second.loadProgress()

        #expect(account.preferences.onboardingCompleted == true)
        #expect(sink.appliedHour == 7)
        #expect(sink.appliedMinute == 5)
        #expect(sink.appliedEnabled == true)
    }

    @Test("the launch-time pending sync delivers the reminder answer it replays")
    func pendingSyncDeliversTheReminderAnswer() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(
            account,
            repository: offline,
            preferences: prefs,
            notificationsGranted: true
        )
        model.currentStep = .notifications
        model.reminderHour = 6
        model.reminderMinute = 45
        await model.requestNotificationsAndAdvance()

        let sink = RecordingOnboardingReminderSink()
        let sync = OnboardingPendingCompletionSync(
            repository: MockOnboardingRepository(),
            draftStore: account.draftStore,
            preferences: prefs,
            reminderSink: sink
        )
        #expect(await sync.flush())

        #expect(sink.appliedHour == 6)
        #expect(sink.appliedMinute == 45)
        #expect(sink.appliedEnabled == true)
    }

    @Test("the launch-time pending sync leaves the reminder alone when nothing was decided")
    func pendingSyncLeavesAnUndecidedReminderAlone() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: offline, preferences: prefs)
        model.currentStep = .dailyGoal
        await model.skip()

        let sink = RecordingOnboardingReminderSink()
        let sync = OnboardingPendingCompletionSync(
            repository: MockOnboardingRepository(),
            draftStore: account.draftStore,
            preferences: prefs,
            reminderSink: sink
        )
        #expect(await sync.flush())

        #expect(sink.applyCount == 0)
        #expect(sink.appliedEnabled == nil)
    }

    // MARK: - a confirmed completion cannot cancel its own reminder hand-off

    /// Every delivery site runs inside a SwiftUI `.task`, and the commit that
    /// triggers the delivery is the commit that tears that task down —
    /// `onboardingCompleted` dismisses the cover and flips
    /// `OnboardingReplayTrigger.hasLeftOnboarding`. The production sink no-ops
    /// under cancellation, and the same commit clears the draft, so an inherited
    /// cancellation loses the answer permanently.
    @Test("a replay confirmed from a cancelled task still delivers the reminder answer")
    func replayDeliversTheReminderEvenWhenItsTaskIsCancelled() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let first = makeOnboardingModel(
            account,
            repository: offline,
            preferences: prefs,
            notificationsGranted: true
        )
        first.currentStep = .notifications
        first.reminderHour = 7
        first.reminderMinute = 5
        await first.requestNotificationsAndAdvance()
        #expect(account.draftStore.load()?.completionPending == true)

        // Relaunch with network. Cancelling before the task is scheduled makes
        // `Task.isCancelled` true for the whole body — the same state the real
        // `.task` is in the instant `onboardingCompleted` flips.
        let sink = CancellationObservingReminderSink()
        let second = makeOnboardingModel(
            account,
            repository: MockOnboardingRepository(),
            preferences: prefs,
            reminderSink: sink
        )
        let run = Task { @MainActor in await second.loadProgress() }
        run.cancel()
        await run.value

        #expect(prefs.onboardingCompleted == true)
        #expect(account.draftStore.load() == nil)
        #expect(sink.applyCount == 1)
        #expect(sink.sawCancellation == false)
        #expect(sink.appliedHour == 7)
        #expect(sink.appliedMinute == 5)
        #expect(sink.appliedEnabled == true)
    }

    @Test("the launch-time pending sync delivers the reminder from a cancelled task too")
    func pendingSyncDeliversTheReminderEvenWhenItsTaskIsCancelled() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(
            account,
            repository: offline,
            preferences: prefs,
            notificationsGranted: true
        )
        model.currentStep = .notifications
        model.reminderHour = 6
        model.reminderMinute = 45
        await model.requestNotificationsAndAdvance()

        let sink = CancellationObservingReminderSink()
        let sync = OnboardingPendingCompletionSync(
            repository: MockOnboardingRepository(),
            draftStore: account.draftStore,
            preferences: prefs,
            reminderSink: sink
        )
        // `flush()` sets `onboardingCompleted`, which changes the trigger identity
        // and so cancels the `.task(id:)` it is running in.
        let run = Task { @MainActor in await sync.flush() }
        run.cancel()
        #expect(await run.value)

        #expect(sink.applyCount == 1)
        #expect(sink.sawCancellation == false)
        #expect(sink.appliedHour == 6)
        #expect(sink.appliedMinute == 45)
        #expect(sink.appliedEnabled == true)
    }

    // MARK: - the queued promise is kept by a mechanism that actually fires

    /// The queued copy tells the user their answers are sent the next time they
    /// open ChapterFlow with a connection. That is only true if the replay is
    /// triggered by something other than a cold launch: regaining the network
    /// while the app stays open must arm it too.
    @Test("regaining the network arms the replay without a relaunch")
    func replayIsArmedByReachabilityNotOnlyByLaunch() {
        let offline = OnboardingReplayTrigger(
            accountID: "a",
            isForeground: true,
            isReachable: false,
            hasLeftOnboarding: true
        )
        let online = OnboardingReplayTrigger(
            accountID: "a",
            isForeground: true,
            isReachable: true,
            hasLeftOnboarding: true
        )
        #expect(offline.shouldAttempt == false)
        #expect(online.shouldAttempt)
        // The value must actually change, or `.task(id:)` would never re-run.
        #expect(offline != online)
    }

    @Test("the replay stays disarmed in the background and while the flow is on screen")
    func replayIsDisarmedWhenItCannotOrMustNotRun() {
        let backgrounded = OnboardingReplayTrigger(
            accountID: "a",
            isForeground: false,
            isReachable: true,
            hasLeftOnboarding: true
        )
        // The live OnboardingModel owns the write while the cover is up; a second
        // writer could clear the draft underneath it.
        let stillOnboarding = OnboardingReplayTrigger(
            accountID: "a",
            isForeground: true,
            isReachable: true,
            hasLeftOnboarding: false
        )
        #expect(backgrounded.shouldAttempt == false)
        #expect(stillOnboarding.shouldAttempt == false)
    }

    @Test("switching accounts re-arms the replay for the newly active account")
    func replayIsRearmedOnAccountSwitch() {
        let accountA = OnboardingReplayTrigger(
            accountID: "a",
            isForeground: true,
            isReachable: true,
            hasLeftOnboarding: true
        )
        let accountB = OnboardingReplayTrigger(
            accountID: "b",
            isForeground: true,
            isReachable: true,
            hasLeftOnboarding: true
        )
        #expect(accountA != accountB)
    }

    // MARK: - the reading-order answer has a consumer, so it stays askable

    /// The web reader consumes `settings.onboarding.chapterOrder`:
    /// `applyOnboardingDefaults` in `app/book/hooks/useBookPreferences.ts` maps
    /// `"scenarios_first"` to `reading.defaultChapterTab = "examples"`, which
    /// `useReaderSettings` reads as the chapter's opening tab. The answer is
    /// therefore live for the account, and the iOS flow must let the user give
    /// it rather than post the model default on every completion.
    @Test("the reading-order control offers every value the wire accepts")
    func readingOrderControlCoversTheContract() {
        let offered = ReadingPrefsStepView.chapterOrderOptions.map(\.order)
        #expect(Set(offered) == Set(ChapterOrder.allCases))
    }

    @Test("choosing scenarios-first in the reading-prefs step reaches the wire")
    func readingOrderChoiceReachesTheWire() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()

        let model = makeOnboardingModel(account, repository: repo)
        model.currentStep = .readingPrefs
        model.chapterOrder = .scenariosFirst
        await model.advance()
        model.currentStep = .notifications
        await model.skip()

        let progress = await repo.savedProgressBodies
        #expect(progress.first?.chapterOrder == "scenarios_first")
        let bodies = await repo.completeBodies
        #expect(bodies.first?.chapterOrder == "scenarios_first")
    }

    @Test("the reminder seam formats the server's canonical HH:mm string")
    func reminderTimeStringIsCanonical() {
        #expect(onboardingReminderTimeString(hour: 7, minute: 5) == "07:05")
        #expect(onboardingReminderTimeString(hour: 20, minute: 0) == "20:00")
        #expect(onboardingReminderTimeString(hour: 99, minute: -4) == "23:00")
    }

    @Test("interests, tone, and goal reach their durable stores and the server body")
    func answersReachTheirStoresAndTheWire() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let repo = MockOnboardingRepository()
        let prefs = account.preferences

        let model = makeOnboardingModel(account, repository: repo, preferences: prefs)
        model.currentStep = .notifications
        model.selectedInterestIds = ["leadership"]
        model.readingTone = .gentle
        model.dailyGoalMinutes = 30
        model.chapterOrder = .scenariosFirst
        await model.advance()

        // Local consumers.
        #expect(prefs.interestIds == ["leadership"])
        #expect(prefs.readingTone == .gentle)
        #expect(account.goalStore.dailyGoalMinutes == 30)

        // Server consumer (starter prescription scores against `interests`).
        let bodies = await repo.completeBodies
        #expect(bodies.first?.interests == ["leadership"])
        #expect(bodies.first?.tone == "gentle")
        #expect(bodies.first?.dailyGoal == 30)
        #expect(bodies.first?.chapterOrder == "scenarios_first")
    }

    // MARK: Terms (NL-app-store-submission-09, red-team targets I and J)

    @Test("terms endpoints use GET and POST /book/me/terms")
    func termsEndpointsUseTheRoute() throws {
        #expect(Endpoints.getTermsStatus().method == .get)
        #expect(Endpoints.getTermsStatus().path == "/book/me/terms")
        let post = try Endpoints.postTermsAcceptance(try #require(TermsAcceptanceBody(version: "v", documents: [.terms])))
        #expect(post.method == .post)
        #expect(post.path == "/book/me/terms")
    }

    @Test("LiveOnboardingRepository sends the terms GET and POST through its API client")
    func liveRepositorySendsTheTermsRequests() async throws {
        let client = MockAPIClient()
        let status = #"{"currentTermsVersion":"v9","requiresTermsAcceptance":false,"requiresConductAcceptance":false}"#
        await client.setStub(.success(Data(status.utf8)), for: "/book/me/terms")
        let repo = LiveOnboardingRepository(apiClient: client)

        #expect(try await repo.fetchTermsStatus().currentTermsVersion == "v9")
        let request = try #require(TermsAcceptanceBody(version: "v9", documents: [.terms, .conduct]))
        #expect(try await repo.acceptTerms(request).decision(for: [.terms, .conduct]) == .confirmed)
        let sent = await client.recordedEndpoints
        #expect(sent.map(\.method) == [.get, .post])
        #expect(sent.map(\.path) == ["/book/me/terms", "/book/me/terms"])
        // Compared as JSON, not as bytes: the encoder sets no key order, so two
        // encodings of the same body may order `version` and `documents` differently.
        let sentBody = try #require(sent.last?.httpBody)
        let posted = try #require(try JSONSerialization.jsonObject(with: sentBody) as? [String: Any])
        #expect(Set(posted.keys) == ["version", "documents"])
        #expect(posted["version"] as? String == "v9")
        #expect(posted["documents"] as? [String] == ["terms", "conduct"])

        // No route (404 before the backend ships it) is a thrown unknown, never "nothing required".
        let absent = LiveOnboardingRepository(apiClient: MockAPIClient())
        await #expect(throws: AppError.self) { try await absent.fetchTermsStatus() }
    }
}
