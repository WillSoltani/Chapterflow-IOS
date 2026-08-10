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

    @Test("a replayed queued completion never switches an existing reminder off")
    func replayDoesNotDisableAnExistingReminder() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = RecordingOnboardingReminderSink()

        // Run 1 finishes offline, so a pending record is durably stored.
        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let first = makeOnboardingModel(account, repository: offline, reminderSink: sink)
        first.currentStep = .notifications
        await first.requestNotificationsAndAdvance()
        #expect(sink.applyCount == 0)

        // Run 2 replays it. No notification decision was made in this run, so
        // the seam must stay untouched rather than assert "reminders off".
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
}
