import Foundation
import CoreKit
import Networking
import Persistence

// MARK: - OnboardingPendingCompletionSync

/// Replays an onboarding completion the user finished offline.
///
/// Without this, `continueWithQueuedCompletion()` would be a black hole: the
/// flow closes, the cover never returns, and the owed server write is never
/// made. This runs from the composition root after the flow is gone, so the
/// queued state is a promise the app actually keeps.
///
/// The replay is safe to run on every launch: `POST /complete` is idempotent
/// server-side (read-modify-write profile plus a keyed reward grant), and the
/// draft is cleared only after the server acknowledges.
@MainActor
public struct OnboardingPendingCompletionSync {
    private let repository: any OnboardingRepository
    private let draftStore: OnboardingDraftStore
    private let preferences: AppPreferences

    public init(
        repository: any OnboardingRepository,
        draftStore: OnboardingDraftStore,
        preferences: AppPreferences
    ) {
        self.repository = repository
        self.draftStore = draftStore
        self.preferences = preferences
    }

    /// Sends the queued completion, if one exists.
    ///
    /// - Returns: `true` when a queued completion was confirmed by the server,
    ///   `false` when there was nothing to send or the send did not succeed. A
    ///   failure leaves the durable record intact for the next attempt.
    @discardableResult
    public func flush() async -> Bool {
        guard let draft = draftStore.load(), draft.completionPending else { return false }

        let body = OnboardingCompleteBody(
            interests: draft.interestIds,
            chapterOrder: draft.chapterOrder.rawValue,
            tone: draft.readingTone,
            dailyGoal: draft.dailyGoalMinutes,
            reminderHour: draft.reminderHour,
            reminderMinute: draft.reminderMinute
        )

        do {
            try await repository.complete(body)
        } catch {
            return false
        }

        draftStore.clear()
        preferences.onboardingCompleted = true
        return true
    }
}
