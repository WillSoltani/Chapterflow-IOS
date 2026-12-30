import Foundation
import Testing
import CoreKit
import Persistence
@testable import OnboardingFeature
import Observation
import Synchronization

// MARK: - Recording request

/// Counts how many times the *system* authorization dialog was asked for.
///
/// `@MainActor` so the count can be read without a lock: the coordinator that
/// drives it is main-actor isolated and so is every test here.
@MainActor
private final class SystemPromptSpy {
    private(set) var requestCount = 0
    var granted = true
    /// Runs while iOS is asking, before its answer is handed back.
    var whileAsking: (() -> Void)?

    /// The closure handed to the coordinator. Every increment here is a real
    /// `requestAuthorization` in production — that is the whole point of
    /// counting them.
    func request() -> @Sendable () async -> Bool {
        { [self] in
            await MainActor.run {
                self.requestCount += 1
                self.whileAsking?()
                return self.granted
            }
        }
    }
}

// MARK: - Coordinator

@MainActor
@Suite("WP-ONB-03 — notification pre-prompt")
struct NotificationPrePromptTests {

    private func makeCoordinator(
        _ spy: SystemPromptSpy
    ) -> NotificationPromptCoordinator {
        NotificationPromptCoordinator(requestSystemAuthorization: spy.request())
    }

    // MARK: The acceptance criterion

    /// WP-ONB-03 acceptance 3, stated against the object that owns the rule.
    ///
    /// A view-level version of this ("the decline branch does not call it")
    /// would pass forever and prove nothing the next edit could not undo.
    @Test("declining the pre-prompt never triggers the system dialog")
    func decliningNeverSpendsTheSystemDialog() async {
        let spy = SystemPromptSpy()
        let coordinator = makeCoordinator(spy)

        coordinator.decline()

        #expect(coordinator.decision == .declined)
        #expect(spy.requestCount == 0)

        // And it stays unspent even if something downstream asks for it: the
        // coordinator refuses rather than trusting its callers.
        let verdict = await coordinator.requestSystemAuthorizationIfPermitted()
        #expect(verdict == nil, "a declined pre-prompt must not resolve to a verdict")
        #expect(spy.requestCount == 0)
        #expect(coordinator.systemPromptRemainsUnspent)
    }

    @Test("the system dialog is never spent before the pre-prompt is answered")
    func unansweredPrePromptCannotSpendTheDialog() async {
        let spy = SystemPromptSpy()
        let coordinator = makeCoordinator(spy)

        #expect(coordinator.decision == .unanswered)
        let verdict = await coordinator.requestSystemAuthorizationIfPermitted()

        #expect(verdict == nil)
        #expect(spy.requestCount == 0)
    }

    @Test("accepting records the intent without spending the dialog")
    func acceptingDoesNotImmediatelySpendTheDialog() {
        let spy = SystemPromptSpy()
        let coordinator = makeCoordinator(spy)

        coordinator.accept()

        #expect(coordinator.decision == .accepted)
        #expect(coordinator.owesSystemPrompt)
        #expect(spy.requestCount == 0, "a kill between accept and commit must leave the dialog unspent")
    }

    @Test("an accepted pre-prompt spends the dialog exactly once")
    func acceptedPrePromptSpendsTheDialogOnce() async {
        let spy = SystemPromptSpy()
        let coordinator = makeCoordinator(spy)
        coordinator.accept()

        let first = await coordinator.requestSystemAuthorizationIfPermitted()
        let second = await coordinator.requestSystemAuthorizationIfPermitted()

        #expect(first == true)
        #expect(second == nil, "the one-shot resource must not be asked for twice")
        #expect(spy.requestCount == 1)
        #expect(coordinator.owesSystemPrompt == false)
        #expect(coordinator.systemAuthorizationGranted == true)
    }

    @Test("a denied system verdict is recorded as denied, not as unknown")
    func deniedVerdictIsRecorded() async {
        let spy = SystemPromptSpy()
        spy.granted = false
        let coordinator = makeCoordinator(spy)
        coordinator.accept()

        let verdict = await coordinator.requestSystemAuthorizationIfPermitted()

        #expect(verdict == false)
        #expect(coordinator.systemAuthorizationGranted == false)
        #expect(spy.requestCount == 1)
    }

    /// "Not now" must not leave a dead control behind it. A user who changes
    /// their mind on the same run can still accept, and only *then* is the
    /// dialog spendable — which is the narrow guarantee the criterion asks for.
    @Test("a decline can be reversed by an explicit accept, and only by one")
    func declineIsNotAOneWayDoorButOnlyAcceptOpensIt() async {
        let spy = SystemPromptSpy()
        let coordinator = makeCoordinator(spy)

        coordinator.decline()
        #expect(await coordinator.requestSystemAuthorizationIfPermitted() == nil)
        #expect(spy.requestCount == 0)

        coordinator.accept()
        #expect(await coordinator.requestSystemAuthorizationIfPermitted() == true)
        #expect(spy.requestCount == 1)
    }

    // MARK: The flow's use of it

    @Test("the flow's decline path spends nothing and records an explicit no")
    func flowDeclinePathSpendsNothing() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let spy = SystemPromptSpy()
        let sink = RecordingOnboardingReminderSink()
        let model = OnboardingModel(
            preferences: account.preferences,
            repository: MockOnboardingRepository(),
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: SessionWorkPermit(),
            reminderSink: sink,
            requestNotificationAuthorization: spy.request()
        )
        model.currentStep = .notifications

        model.declineNotificationPrePrompt()

        #expect(model.notificationPrePromptDecision == .declined)
        #expect(model.notificationsAuthorized == false)
        #expect(model.systemNotificationPromptRequestCount == 0)
        #expect(model.owesSystemNotificationPrompt == false)
        // The decline lands the user on the first shelf, not back in a form.
        #expect(model.currentStep == .completed)

        // Finishing from there stays silent too.
        await model.advance()
        #expect(spy.requestCount == 0, "finishing after a decline must not spend the system dialog")
        #expect(sink.appliedEnabled == false)
    }

    @Test("the flow's accept path defers the dialog to the closing tap, then spends it once")
    func flowAcceptPathSpendsTheDialogOnClose() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let spy = SystemPromptSpy()
        let sink = RecordingOnboardingReminderSink()
        let model = OnboardingModel(
            preferences: account.preferences,
            repository: MockOnboardingRepository(),
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: SessionWorkPermit(),
            reminderSink: sink,
            requestNotificationAuthorization: spy.request()
        )
        model.currentStep = .notifications

        model.acceptNotificationPrePrompt()

        #expect(model.currentStep == .completed)
        #expect(model.owesSystemNotificationPrompt)
        #expect(spy.requestCount == 0)
        // Unknown, not denied: the user has not been asked yet.
        #expect(model.notificationsAuthorized == nil)

        await model.requestNotificationsAndAdvance()

        #expect(spy.requestCount == 1)
        #expect(model.notificationsAuthorized == true)
        #expect(sink.appliedEnabled == true)
        #expect(account.preferences.onboardingCompleted)
    }

    /// The shelf stays on screen when the completion write fails. After Don't
    /// Allow the recorded answer is "no reminder", so it may not say "saved".
    @Test("the shelf promises a daily reminder only while one can still start")
    func shelfReminderFollowsTheAnswer() async {
        for (granted, promised) in [(true, true), (false, false)] {
            let env = OnboardingTestEnvironment(); defer { env.tearDown() }
            let account = env.account("a")
            let spy = SystemPromptSpy()
            spy.granted = granted
            let repository = MockOnboardingRepository()
            await repository.setCompleteShouldThrow(AppError.offline)
            let model = OnboardingModel(
                preferences: account.preferences,
                repository: repository,
                goalStore: account.goalStore,
                draftStore: account.draftStore,
                workPermit: SessionWorkPermit(),
                requestNotificationAuthorization: spy.request()
            )
            model.currentStep = .notifications
            #expect(!model.expectsDailyReminder, "nothing was answered yet")

            // A change of mind counts: the last answer decides.
            model.declineNotificationPrePrompt()
            #expect(!model.expectsDailyReminder)
            model.acceptNotificationPrePrompt()
            #expect(model.expectsDailyReminder)

            // Asking iOS already redraws the shelf once, so the watch for the
            // answer starts while iOS is still asking.
            let redraws = Mutex(0)
            spy.whileAsking = {
                withObservationTracking {
                    _ = model.expectsDailyReminder
                } onChange: {
                    redraws.withLock { $0 += 1 }
                }
            }
            await model.requestNotificationsAndAdvance()
            #expect(!account.preferences.onboardingCompleted, "the shelf must still be on screen")
            #expect(model.expectsDailyReminder == promised)
            #expect(redraws.withLock { $0 } == 1, "the shelf was never told that iOS answered")
        }
    }

    /// The strongest form of the acceptance criterion: even the accept-and-
    /// finish path cannot resurrect a decline. Without this, a closing tap that
    /// reached `requestNotificationsAndAdvance()` on a declined run would spend
    /// the one-shot dialog the decline was supposed to protect.
    @Test("a finishing path cannot turn a decline into a system dialog")
    func finishingAfterADeclineStillSpendsNothing() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let spy = SystemPromptSpy()
        let model = OnboardingModel(
            preferences: account.preferences,
            repository: MockOnboardingRepository(),
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: SessionWorkPermit(),
            requestNotificationAuthorization: spy.request()
        )
        model.currentStep = .notifications
        model.declineNotificationPrePrompt()

        await model.requestNotificationsAndAdvance()

        #expect(spy.requestCount == 0)
        #expect(model.notificationPrePromptDecision == .declined)
        #expect(model.notificationsAuthorized == false)
        #expect(account.preferences.onboardingCompleted, "the flow must still finish")
    }

    /// The pre-prompt is asked at streak setup and nowhere else. Walking the
    /// earlier steps must leave the dialog untouched — a value-prop screen or an
    /// interests grid that reached `UNUserNotificationCenter` would be exactly
    /// the ambush the pre-prompt exists to prevent.
    @Test("no step before streak setup can reach the system dialog")
    func earlierStepsNeverSpendTheDialog() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let spy = SystemPromptSpy()
        let model = OnboardingModel(
            preferences: account.preferences,
            repository: MockOnboardingRepository(),
            goalStore: account.goalStore,
            draftStore: account.draftStore,
            workPermit: SessionWorkPermit(),
            requestNotificationAuthorization: spy.request()
        )

        model.selectedInterestIds = ["psychology"]
        await model.advance()   // welcome  → interests
        await model.advance()   // interests → readingPrefs
        await model.advance()   // readingPrefs → dailyGoal
        await model.advance()   // dailyGoal → notifications

        #expect(model.currentStep == .notifications)
        #expect(spy.requestCount == 0)
        #expect(model.notificationPrePromptDecision == .unanswered)
    }
}
