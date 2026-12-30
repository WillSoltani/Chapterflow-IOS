import Foundation
import CoreKit
import Networking
import Persistence

// MARK: - OnboardingReplayTrigger

/// The identity a composition root feeds to `.task(id:)` so a queued onboarding
/// completion is replayed whenever it could plausibly succeed.
///
/// A cold launch is not enough. A user who finishes onboarding offline and then
/// regains network without ever relaunching would otherwise keep waiting: the
/// only other trigger — the active account id — does not change when
/// connectivity returns. Including the foreground and reachability signals makes
/// the queued state a promise the app can keep, and `.task(id:)` cancels the
/// previous attempt before starting the next, so the replays cannot overlap.
public struct OnboardingReplayTrigger: Equatable, Sendable {
    public let accountID: String?
    public let isForeground: Bool
    public let isReachable: Bool
    /// Whether the onboarding flow has already been left. While it is still on
    /// screen ``OnboardingModel`` owns the completion write, and a second writer
    /// racing it could clear the draft under the live model.
    public let hasLeftOnboarding: Bool

    public init(
        accountID: String?,
        isForeground: Bool,
        isReachable: Bool,
        hasLeftOnboarding: Bool
    ) {
        self.accountID = accountID
        self.isForeground = isForeground
        self.isReachable = isReachable
        self.hasLeftOnboarding = hasLeftOnboarding
    }

    /// Whether a replay is worth attempting for this trigger value. A background
    /// or offline app skips the round trip rather than burning a failed attempt,
    /// and a flow still on screen keeps sole ownership of its own write.
    public var shouldAttempt: Bool { isForeground && isReachable && hasLeftOnboarding }
}

// MARK: - OnboardingPendingCompletionSync

/// Replays an onboarding completion the user finished offline.
///
/// Without this, `continueWithQueuedCompletion()` would be a black hole: the
/// flow closes, the cover never returns, and the owed server write is never
/// made. This runs from the composition root after the flow is gone, so the
/// queued state is a promise the app actually keeps.
///
/// The replay is safe to run on every launch, foreground, and reachability
/// change: `POST /complete` is idempotent server-side (read-modify-write profile
/// plus a keyed reward grant), and the draft is cleared only after the server
/// acknowledges.
///
/// The replay also carries the **reminder answer**. The completion route stores
/// no `reminderHour`/`reminderMinute`, so the daily reminder can only ever be
/// scheduled by this device; a replay that dropped the recorded decision would
/// lose it permanently rather than deferring it.
@MainActor
public struct OnboardingPendingCompletionSync {
    private let repository: any OnboardingRepository
    private let draftStore: OnboardingDraftStore
    private let preferences: AppPreferences
    private let reminderSink: (any OnboardingReminderSink)?

    public init(
        repository: any OnboardingRepository,
        draftStore: OnboardingDraftStore,
        preferences: AppPreferences,
        reminderSink: (any OnboardingReminderSink)? = nil
    ) {
        self.repository = repository
        self.draftStore = draftStore
        self.preferences = preferences
        self.reminderSink = reminderSink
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

        // Read again: the flow may have delivered the answer itself while the
        // request was in flight (``OnboardingDraftStore/clearDeliveredReminderAnswer()``).
        let answered = draftStore.load()
        draftStore.clear()
        preferences.onboardingCompleted = true
        if let answered { await deliverReminderChoice(from: answered) }
        return true
    }

    /// Delivers the reminder answer recorded in the draft to its scheduler.
    ///
    /// An absent decision is unknown, not "declined": leaving the sink untouched
    /// is what stops a replay from switching off a reminder the user turned on
    /// in Settings.
    ///
    /// Setting `onboardingCompleted` above changes
    /// ``OnboardingReplayTrigger/hasLeftOnboarding``, which cancels the very
    /// `.task(id:)` this method is running in — and the draft carrying the answer
    /// is already gone. The hand-off therefore runs through
    /// ``deliverOnboardingReminder(to:hour:minute:enabled:)``, which does not
    /// inherit that cancellation.
    private func deliverReminderChoice(from draft: OnboardingDraft) async {
        guard let sink = reminderSink, let authorized = draft.notificationsAuthorized else {
            return
        }
        await deliverOnboardingReminder(
            to: sink,
            hour: draft.reminderHour,
            minute: draft.reminderMinute,
            enabled: authorized
        )
    }
}
