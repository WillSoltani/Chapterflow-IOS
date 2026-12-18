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

}
