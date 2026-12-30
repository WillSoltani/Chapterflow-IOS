import Testing
import Foundation
import CoreKit
import Persistence
import Networking
@testable import OnboardingFeature

// MARK: - The queued completion is a promise the app can still keep (WP-ONB-02)

/// A finished-but-unacknowledged run tells the user, in so many words, that
/// ChapterFlow will finish setting up their account the next time they open it
/// with a connection. That claim is only honest while the durable record behind
/// it survives every intervening code path.
///
/// Lives apart from `OnboardingDurabilityTests` because that file is at the
/// 600-line ceiling; the coverage is the same family.
@Suite("Onboarding queued completion")
@MainActor
struct OnboardingQueuedCompletionTests {

    /// The partial outage the other durability tests miss: they fail both calls
    /// together, but `POST /complete` and `GET /progress` are different handlers,
    /// so the heavy write can keep failing while the light read succeeds. The
    /// reconcile path must not use that read as a reason to rewrite the draft
    /// with `completionPending: false` — the model still reports `.queued` and
    /// the banner still promises a replay, so erasing the record turns a
    /// deferred write into one no launch can ever find.
    @Test("a reconcile that only the completion write fails keeps the queued record")
    func partialOutageKeepsTheQueuedRecord() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let prefs = account.preferences

        let repo = MockOnboardingRepository(
            stubbedProgress: OnboardingServerProgress(step: "notifications")
        )
        await repo.setCompleteShouldThrow(AppError.offline)
        let first = makeOnboardingModel(account, repository: repo, preferences: prefs)
        first.currentStep = .notifications
        first.selectedInterestIds = ["business"]
        await first.skip()
        #expect(first.hasQueuedCompletion)
        #expect(account.draftStore.load()?.completionPending == true)

        // Relaunch. The completion route is still 5xx/offline; the progress read
        // succeeds and returns what the earlier PATCHes stored.
        let second = makeOnboardingModel(account, repository: repo, preferences: prefs)
        #expect(second.hasQueuedCompletion)
        await second.loadProgress()

        // The promise the UI is making must still have a durable record behind it.
        #expect(second.hasQueuedCompletion)
        #expect(second.completionState == .queued)
        #expect(account.draftStore.load()?.completionPending == true)

        // …and that record must still be replayable on a later launch.
        let onlineRepo = MockOnboardingRepository()
        let sync = OnboardingPendingCompletionSync(
            repository: onlineRepo,
            draftStore: account.draftStore,
            preferences: prefs
        )
        #expect(await sync.flush())
        let bodies = await onlineRepo.completeBodies
        #expect(bodies.count == 1)
        #expect(bodies.first?.interests == ["business"])
    }

    // MARK: - the answer is delivered once

    /// The sink turns the account's push switch on for a granted answer. A
    /// second delivery on a later launch would turn it back on for a reader who
    /// has switched it off in Settings since.
    @Test("an answer delivered on the queued exit is not delivered again by the replay")
    func replayDoesNotRepeatADeliveredAnswer() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = RecordingOnboardingReminderSink()
        let model = await finishedOffline(account, sink: sink)
        #expect(sink.applyCount == 0)

        await model.continueWithQueuedCompletion()
        #expect(sink.applyCount == 1)
        #expect(account.draftStore.load()?.completionPending == true)

        let sync = OnboardingPendingCompletionSync(
            repository: MockOnboardingRepository(),
            draftStore: account.draftStore,
            preferences: account.preferences,
            reminderSink: sink
        )
        #expect(await sync.flush())
        #expect(sink.applyCount == 1)
    }

    /// Leaving the flow arms the replay at once, so its request can be in
    /// flight while the flow delivers the answer itself.
    @Test("a replay in flight while the flow delivers the answer does not deliver it again")
    func overlappingReplayDoesNotRepeatTheAnswer() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = RecordingOnboardingReminderSink()
        let model = await finishedOffline(account, sink: sink)
        #expect(sink.applyCount == 0)

        let sync = OnboardingPendingCompletionSync(
            repository: DuringCompletionRepository { await model.continueWithQueuedCompletion() },
            draftStore: account.draftStore,
            preferences: account.preferences,
            reminderSink: sink
        )
        #expect(await sync.flush())
        #expect(sink.applyCount == 1)
    }

    /// The completion write can land while its answer is lost. The next launch
    /// may then learn from the lighter read that the account is onboarded, and
    /// the reader's answer is still owed.
    @Test("an answer still owed is delivered when the server proves completion")
    func provenCompletionDeliversTheOwedAnswer() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let undelivered = RecordingOnboardingReminderSink()
        _ = await finishedOffline(account, sink: undelivered)
        #expect(undelivered.applyCount == 0)

        let repo = MockOnboardingRepository(stubbedCompleted: true)
        await repo.setCompleteShouldThrow(AppError.offline)
        let sink = RecordingOnboardingReminderSink()
        let relaunched = makeOnboardingModel(account, repository: repo, reminderSink: sink)
        await relaunched.loadProgress()

        #expect(account.preferences.onboardingCompleted)
        #expect(account.draftStore.load() == nil)
        #expect(sink.applyCount == 1)
        #expect(sink.appliedEnabled == true)
    }

    /// The run was never finished here, so nothing is owed. The account was
    /// onboarded elsewhere, and its reader may have set the reminder there since.
    @Test("an answer from a run never finished here is not delivered when the server proves completion")
    func provenCompletionDropsAnUnfinishedAnswer() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let first = makeOnboardingModel(account, repository: MockOnboardingRepository())
        first.currentStep = .notifications
        first.declineNotificationPrePrompt()
        #expect(account.draftStore.load()?.notificationsAuthorized == false)
        #expect(account.draftStore.load()?.completionPending == false)

        let sink = RecordingOnboardingReminderSink()
        let relaunched = makeOnboardingModel(
            account, repository: MockOnboardingRepository(stubbedCompleted: true), reminderSink: sink
        )
        await relaunched.loadProgress()

        #expect(account.preferences.onboardingCompleted)
        #expect(account.draftStore.load() == nil)
        #expect(sink.applyCount == 0)
    }

    /// The hand-off waits for the settings request. An app killed during that
    /// wait must not leave an answer for a later launch to deliver again.
    @Test("the queued exit gives up its record of the answer before the hand-off waits")
    func queuedExitClearsTheAnswerBeforeTheHandOff() async {
        let env = OnboardingTestEnvironment(); defer { env.tearDown() }
        let account = env.account("a")
        let sink = DraftReadingReminderSink(draftStore: account.draftStore)
        let model = await finishedOffline(account, sink: sink)
        #expect(sink.appliedEnabled == nil)

        await model.continueWithQueuedCompletion()

        #expect(sink.appliedEnabled == true)
        #expect(sink.draftDuringHandOff?.completionPending == true)
        #expect(sink.draftDuringHandOff?.notificationsAuthorized == nil)
    }

    /// A run finished with notifications allowed whose completion write failed.
    private func finishedOffline(
        _ account: OnboardingTestAccount,
        sink: any OnboardingReminderSink
    ) async -> OnboardingModel {
        let offline = MockOnboardingRepository()
        await offline.setCompleteShouldThrow(AppError.offline)
        let model = makeOnboardingModel(account, repository: offline, reminderSink: sink)
        model.currentStep = .notifications
        await model.requestNotificationsAndAdvance()
        #expect(model.hasQueuedCompletion)
        return model
    }
}

/// Reads the stored draft at the moment the answer is handed over.
@MainActor
private final class DraftReadingReminderSink: OnboardingReminderSink {
    private let draftStore: OnboardingDraftStore
    private(set) var appliedEnabled: Bool?
    private(set) var draftDuringHandOff: OnboardingDraft?

    init(draftStore: OnboardingDraftStore) { self.draftStore = draftStore }

    func applyOnboardingReminder(hour: Int, minute: Int, enabled: Bool) async {
        appliedEnabled = enabled
        draftDuringHandOff = draftStore.load()
    }
}

/// Accepts a completion, running `during` before it answers.
private struct DuringCompletionRepository: OnboardingRepository {
    let during: @MainActor @Sendable () async -> Void

    func fetchRemoteState() async throws -> OnboardingRemoteState { throw AppError.offline }
    func saveProgress(_ body: OnboardingProgressBody) async throws {}
    func complete(_ body: OnboardingCompleteBody) async throws { await during() }
    func fetchTermsStatus() async throws -> TermsAcceptanceStatus { throw AppError.offline }
    func acceptTerms(_ request: TermsAcceptanceBody) async throws -> TermsAcceptanceStatus { throw AppError.offline }
}
