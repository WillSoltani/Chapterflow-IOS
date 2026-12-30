import SwiftUI
import Persistence
import Networking
import UserNotifications
import CoreKit

// MARK: - OnboardingModel

/// The view model that drives the first-run onboarding flow.
///
/// ### Truth model (CF-046)
///
/// - **The server owns completion.** `preferences.onboardingCompleted` is set
///   only after `POST /complete` is acknowledged, or after the user explicitly
///   chooses to continue with a *durably queued* completion.
/// - **The device owns resume.** Every answer is written to
///   ``OnboardingDraftStore`` before any network call, so a background, kill,
///   relaunch, or flat network resumes the run instead of restarting it.
/// - **Unknown is not empty.** A failed or silent server answer never clears the
///   local draft, never grants completion, and never re-onboards a user the
///   server has already marked complete.
///
/// All durable state is account-scoped by construction: the preferences, goal
/// store, and draft store handed in at the composition root already carry the
/// active account's key prefix.
@Observable
@MainActor
public final class OnboardingModel {

    // MARK: Flow state

    /// The step currently displayed to the user.
    /// Internal setter allows tests (via `@testable import`) to seed a specific step.
    public internal(set) var currentStep: OnboardingStep = .welcome

    /// `true` while a server request is in flight.
    public private(set) var isLoading: Bool = false

    /// What the flow can currently claim about finishing onboarding.
    /// Internal setter lets render-guard tests (via `@testable import`) seed a state.
    public internal(set) var completionState: OnboardingCompletionState = .idle

    /// `true` when a finished run is durably recorded but not yet server-confirmed.
    public internal(set) var hasQueuedCompletion: Bool = false

    /// The first-run Terms and Conduct gate (NL-app-store-submission-09). Its
    /// state machine is in `TermsAgreementView.swift`; nothing past `.welcome`
    /// is written or completed until it is `.confirmed`.
    var termsGate: OnboardingTermsGate = .idle
    /// The action that met the gate, resumed once acceptance is confirmed.
    @ObservationIgnored var termsGatePendingAction: OnboardingTermsGateAction?

    /// The answers this process's latest progress PATCH carried, set only when
    /// it returned 2xx (CR2-07). In memory only: a relaunch starts at `nil`.
    var confirmedProgressAnswers: OnboardingAnswers?
    /// `true` for the whole of a progress PATCH, from the send to its answer.
    /// Back is refused while it is set (CR2-08), and ``advance()`` starts no
    /// second write, so at most one PATCH is ever outstanding and the flag
    /// clears only when the last one is answered. It is its own flag because
    /// ``isLoading`` is shared: a reconcile that finishes during the PATCH
    /// clears it, and a Back taken then would be undone when the PATCH lands.
    private(set) var isWritingProgress = false

    // MARK: User selections

    /// Interest categories the user has toggled on (step 2).
    public var selectedInterestIds: Set<String> = []

    /// Chapter-reading order (step 3).
    public var chapterOrder: ChapterOrder = .summaryFirst

    /// Teaching tone for default reader sessions (step 3).
    public var readingTone: ReadingTone = .direct

    /// Number of minutes the user wants to read per day (step 4).
    /// Always one of 10 | 20 | 30.
    public var dailyGoalMinutes: Int = DailyGoalStore.defaultGoalMinutes

    /// Hour component of the daily reminder time, 0–23 (step 4).
    public var reminderHour: Int = 20

    /// Minute component of the daily reminder time, 0–59 (step 4).
    public var reminderMinute: Int = 0

    /// Whether the user granted iOS notification authorization during the flow.
    /// `nil` until the notifications step has been answered either way.
    public private(set) var notificationsAuthorized: Bool?

    // MARK: Dependencies

    @ObservationIgnored let repository: any OnboardingRepository
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let goalStore: DailyGoalStore
    @ObservationIgnored let draftStore: OnboardingDraftStore
    @ObservationIgnored let workPermit: SessionWorkPermit
    @ObservationIgnored private let analytics: any AnalyticsClient
    @ObservationIgnored private let reminderSink: (any OnboardingReminderSink)?

    /// Owns the one-shot system notification dialog — see
    /// ``NotificationPromptCoordinator``. The flow never calls
    /// `UNUserNotificationCenter` itself, so "the pre-prompt comes first" is a
    /// rule with an owner rather than a convention each call site keeps.
    @ObservationIgnored private let promptCoordinator: NotificationPromptCoordinator

    // MARK: Init

    public init(
        preferences: AppPreferences,
        repository: any OnboardingRepository,
        goalStore: DailyGoalStore,
        draftStore: OnboardingDraftStore,
        workPermit: SessionWorkPermit,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        reminderSink: (any OnboardingReminderSink)? = nil,
        requestNotificationAuthorization: @escaping @Sendable () async -> Bool = {
            let center = UNUserNotificationCenter.current()
            return (try? await center.requestAuthorization(options: [.alert, .badge, .sound])) ?? false
        }
    ) {
        self.preferences = preferences
        self.repository = repository
        self.goalStore = goalStore
        self.draftStore = draftStore
        self.workPermit = workPermit
        self.analytics = analytics
        self.reminderSink = reminderSink
        self.promptCoordinator = NotificationPromptCoordinator(
            requestSystemAuthorization: requestNotificationAuthorization
        )

        // Seed from persisted stores so the user sees their last-saved values.
        self.readingTone = preferences.readingTone
        self.dailyGoalMinutes = goalStore.dailyGoalMinutes
        self.reminderHour = preferences.reminderHour
        self.reminderMinute = preferences.reminderMinute
        self.selectedInterestIds = Set(preferences.interestIds)

        // The durable draft is the device's resume record; it holds the answers
        // (notably `chapterOrder`) that no other local store keeps.
        if let draft = draftStore.load() {
            apply(draft)
        }
        if draftStore.hasConfirmedTermsAcceptance { termsGate = .confirmed }
    }

    // MARK: Lifecycle

    /// Restores the run, then reconciles with the server.
    ///
    /// The local draft is applied first so the flow is usable with no network at
    /// all. The server is then consulted purely to (a) prove completion for a
    /// returning user and (b) seed a device that has no draft of its own.
    /// A resumed run then waits at the agreement until acceptance is confirmed;
    /// an account the server proved onboarded has already closed the flow.
    public func loadProgress() async {
        await reconcileWithServer()
        if currentStep != .welcome, !preferences.onboardingCompleted {
            _ = await confirmTerms(before: .resume)
        }
    }

    private func reconcileWithServer() async {
        guard let ticket = try? workPermit.begin() else { return }
        isLoading = true
        defer {
            if (try? workPermit.validate(ticket)) != nil {
                isLoading = false
            }
        }

        let hadLocalDraft = draftStore.load() != nil

        if hasQueuedCompletion, await confirmTerms(before: .resume), await flushQueuedCompletion(ticket: ticket) {
            return
        }

        let remote: OnboardingRemoteState
        do {
            remote = try await repository.fetchRemoteState()
        } catch is CancellationError {
            return
        } catch {
            // Unknown authority: keep the durable local resume exactly as it is.
            return
        }

        guard (try? workPermit.validate(ticket)) != nil else { return }

        if remote.provesCompletion {
            let wasFinishedHere = hasQueuedCompletion
            try? workPermit.commit(ticket) {
                completionState = .idle
                hasQueuedCompletion = false
                draftStore.clear()
                preferences.onboardingCompleted = true
            }
            // A run finished here still owes its answer: the completion landed,
            // but its confirmation did not reach the device. A run left before
            // its end owes nothing, and the account was onboarded elsewhere:
            // its old answer must not undo a reminder set there since.
            if wasFinishedHere { await deliverReminderChoice(ticket: ticket) }
            return
        }

        guard let progress = remote.progress else { return }

        try? workPermit.commit(ticket) {
            if hadLocalDraft {
                // This device's answers are never older than the server copy —
                // they are written before every server call — so they stand.
                // Only the *position* is reconciled, and only forwards: another
                // device may legitimately have gone further, but nothing may
                // rewind the user to a step they already answered here.
                adoptStepIfFurther(progress.step)
            } else {
                apply(progress)
            }
            // `hasQueuedCompletion`, not `false`. Reaching here means the
            // completion write is still owed: `flushQueuedCompletion` above
            // returned `false` while the lighter GET succeeded — a routine
            // partial outage, since the two are different handlers. Writing
            // `false` here would erase the durable record while the model still
            // reports `.queued` and the banner still promises a replay, turning
            // a deferred write into a silently dropped one that no later launch
            // can find.
            persistDraft(step: currentStep, completionPending: hasQueuedCompletion)
        }
    }

    /// Moves forward to a server-reported step, never backwards.
    private func adoptStepIfFurther(_ rawStep: String?) {
        guard
            let rawStep,
            let remoteStep = OnboardingStep(rawValue: rawStep),
            remoteStep != .completed,
            let remoteIndex = OnboardingStep.allCases.firstIndex(of: remoteStep),
            let localIndex = OnboardingStep.allCases.firstIndex(of: currentStep),
            remoteIndex > localIndex
        else { return }
        currentStep = remoteStep
    }

    // MARK: Navigation

    /// Advances to the next step, saving progress durably and then to the server.
    ///
    /// Refused while a progress PATCH is in flight: a second Continue would start
    /// a second write whose late answer moves the step again, undoing a Back
    /// taken after the first one landed (CR2-08, invariant 16).
    public func advance() async {
        guard !completionState.isSaving else { return }
        guard await confirmTerms(before: .advance) else { return }
        guard !isWritingProgress else { return }
        guard let ticket = try? workPermit.begin() else { return }
        switch currentStep {
        case .welcome:
            moveToStep(.interests, ticket: ticket)
        case .interests:
            await saveProgressAndMove(to: .readingPrefs, ticket: ticket)
        case .readingPrefs:
            await saveProgressAndMove(to: .dailyGoal, ticket: ticket)
        case .dailyGoal:
            await saveProgressAndMove(to: .notifications, ticket: ticket)
        case .notifications, .completed:
            await completeOnboarding(ticket: ticket)
        }
    }

    /// Skips the remaining steps and finishes the flow.
    ///
    /// Skipping from the notifications step is an explicit "no reminders"
    /// answer; skipping earlier leaves the answer undecided and the daily
    /// reminder stays off until the user turns it on in Settings.
    public func skip() async {
        guard !completionState.isSaving else { return }
        guard await confirmTerms(before: .skip) else { return }
        guard let ticket = try? workPermit.begin() else { return }
        if currentStep == .notifications, notificationsAuthorized == nil {
            notificationsAuthorized = false
        }
        await completeOnboarding(ticket: ticket)
    }

    // MARK: Notification pre-prompt (streak setup)

    /// The user's answer to ChapterFlow's own reminder ask.
    public var notificationPrePromptDecision: NotificationPrePromptDecision {
        promptCoordinator.decision
    }

    /// `true` when an accepted pre-prompt still owes its system dialog.
    ///
    /// The flow reads this to decide whether the closing tap has to spend the
    /// one-shot dialog, so the decision is never taken by a view guessing.
    public var owesSystemNotificationPrompt: Bool { promptCoordinator.owesSystemPrompt }

    /// How many times the system dialog has been requested, for tests and for
    /// the flow's own guard. Zero after a decline, by construction.
    public var systemNotificationPromptRequestCount: Int {
        promptCoordinator.systemPromptRequestCount
    }

    /// Accepts the pre-prompt at streak setup and moves on to the first shelf.
    ///
    /// Accepting records the intent; it does **not** spend the system dialog
    /// yet. The two are separated so a run killed between this screen and the
    /// next comes back with an install whose one-shot dialog is still unspent —
    /// the alternative burns it on a decision the user never finished making.
    public func acceptNotificationPrePrompt() {
        guard let ticket = try? workPermit.begin() else { return }
        promptCoordinator.accept()
        moveToStep(.completed, ticket: ticket)
    }

    /// Declines the pre-prompt at streak setup and moves on to the first shelf.
    ///
    /// Spends nothing: the system dialog stays available for a later, better
    /// moment, which is the entire reason the pre-prompt exists. The answer is
    /// recorded as an explicit "no reminders" so the reminder sink is told —
    /// the same wire ``skip()`` uses from this step.
    public func declineNotificationPrePrompt() {
        guard let ticket = try? workPermit.begin() else { return }
        promptCoordinator.decline()
        try? workPermit.commit(ticket) {
            notificationsAuthorized = false
        }
        moveToStep(.completed, ticket: ticket)
    }

    /// Requests iOS notification authorization and then finishes the flow.
    ///
    /// The accept-and-finish path: it is what the closing tap does for a user
    /// who said yes at streak setup, so the system dialog is spent at the
    /// moment they commit to entering the app rather than two screens earlier.
    /// It records the acceptance itself, so a caller that reaches it without a
    /// prior ``acceptNotificationPrePrompt()`` still cannot bypass the rule —
    /// the pre-prompt is what this method *is*.
    ///
    /// A `nil` verdict means the dialog was not shown (already spent, or
    /// declined). `notificationsAuthorized` is then left exactly as it was:
    /// "not shown" is unknown, never a refusal the user did not give.
    ///
    /// A decline already on the record is **not** overwritten here. Only an
    /// explicit tap on the pre-prompt's accept control may do that, so no
    /// finishing path can turn a "not now" into a system dialog by accident.
    public func requestNotificationsAndAdvance() async {
        guard !completionState.isSaving else { return }
        guard await confirmTerms(before: .requestNotifications) else { return }
        guard let ticket = try? workPermit.begin() else { return }
        if promptCoordinator.decision == .unanswered { promptCoordinator.accept() }
        let granted = await promptCoordinator.requestSystemAuthorizationIfPermitted()
        guard (try? workPermit.validate(ticket)) != nil else { return }
        if let granted { notificationsAuthorized = granted }
        await completeOnboarding(ticket: ticket)
    }

    /// Retries a completion write that previously failed.
    public func retryCompletion() async {
        guard !completionState.isSaving else { return }
        guard await confirmTerms(before: .retryCompletion) else { return }
        guard let ticket = try? workPermit.begin() else { return }
        await completeOnboarding(ticket: ticket)
    }

    /// Leaves onboarding with the completion write explicitly queued.
    ///
    /// Only available once a durable pending-completion record exists. This
    /// unblocks the product UI — onboarding is never an inescapable dead end —
    /// while the account-level profile write stays owed to the server and is
    /// replayed by ``OnboardingPendingCompletionSync``. Nothing server-owned
    /// (entitlement, points, streak) is granted here.
    ///
    /// The reminder answer is delivered on this path even though the server has
    /// not acknowledged completion. It is not server-owned: the reminder is a
    /// local `UNCalendarNotificationTrigger`, its sink write is durable-local,
    /// and the completion route never carries `reminderHour`/`reminderMinute` —
    /// so an answer not delivered here is lost rather than deferred. Its record
    /// is given up before the hand-off, which waits for a request: an app killed
    /// during that wait must not deliver the answer again later.
    public func continueWithQueuedCompletion() async {
        guard hasQueuedCompletion, termsGate == .confirmed else { return }
        guard let ticket = try? workPermit.begin() else { return }
        do {
            try workPermit.commit(ticket) {
                completionState = .queued
                draftStore.clearDeliveredReminderAnswer()
                preferences.onboardingCompleted = true
            }
        } catch {
            return
        }
        await deliverReminderChoice(ticket: ticket)
    }

    // MARK: Private — navigation helpers

    private func moveToStep(_ step: OnboardingStep, ticket: UInt64) {
        try? workPermit.commit(ticket) {
            analytics.track(.onboardingStep(index: OnboardingStep.allCases.firstIndex(of: step) ?? 0))
            persistDraft(step: step, completionPending: false)
            // Motion policy lives in the view, which can read Reduce Motion.
            currentStep = step
        }
    }

    private func saveProgressAndMove(to step: OnboardingStep, ticket: UInt64) async {
        isLoading = true
        defer {
            if (try? workPermit.validate(ticket)) != nil {
                isLoading = false
            }
        }

        do {
            try applyChoicesToStores(ticket: ticket)
            try workPermit.commit(ticket) {
                persistDraft(step: step, completionPending: false)
            }
        } catch {
            return
        }

        let body = progressBody(step: step)
        // A later write withdraws an earlier confirmation until it is answered.
        confirmedProgressAnswers = nil
        // Back stays refused until this PATCH is answered, so no Back can be
        // taken that the move below would undo.
        isWritingProgress = true
        defer { isWritingProgress = false }
        do {
            try await repository.saveProgress(body)
            if (try? workPermit.validate(ticket)) != nil { confirmedProgressAnswers = OnboardingAnswers(body) }
        } catch is CancellationError {
            return
        } catch {
            // Non-fatal: the durable draft above already holds this step's
            // answers, so the run survives without the server round-trip.
        }

        moveToStep(step, ticket: ticket)
    }

    // MARK: Private — completion

    private func completeOnboarding(ticket: UInt64) async {
        completionState = .saving
        isLoading = true
        defer {
            if (try? workPermit.validate(ticket)) != nil {
                isLoading = false
            }
        }

        do {
            try applyChoicesToStores(ticket: ticket)
            // The pending record is durable BEFORE the write is attempted, so a
            // kill mid-request cannot lose a claimed unit of user work.
            try workPermit.commit(ticket) {
                persistDraft(step: .completed, completionPending: true)
                hasQueuedCompletion = true
            }
        } catch {
            if (try? workPermit.validate(ticket)) != nil { completionState = .idle }
            return
        }

        do {
            try await repository.complete(completeBody())
        } catch is CancellationError {
            if (try? workPermit.validate(ticket)) != nil {
                completionState = hasQueuedCompletion ? .queued : .idle
            }
            return
        } catch {
            // The server is authoritative for completion. Keep the flow visible
            // with an explicit, retryable failure so a retry cannot become a
            // false local success.
            guard (try? workPermit.validate(ticket)) != nil else { return }
            completionState = .failed(UserFacingError.mapping(error) ?? UserFacingError(category: .serviceUnavailable))
            return
        }

        try? workPermit.commit(ticket) {
            confirmCompletion()
        }
        await deliverReminderChoice(ticket: ticket)
    }

    /// Replays a durably queued completion. Returns `true` when the server
    /// acknowledged it and the flow can close.
    private func flushQueuedCompletion(ticket: UInt64) async -> Bool {
        do {
            try await repository.complete(completeBody())
        } catch {
            return false
        }
        guard (try? workPermit.validate(ticket)) != nil else { return false }
        try? workPermit.commit(ticket) { confirmCompletion() }
        await deliverReminderChoice(ticket: ticket)
        return true
    }

    /// Hands the reminder answer to its scheduler.
    ///
    /// The decision is durable in ``OnboardingDraft/notificationsAuthorized``,
    /// so a run resumed after a relaunch still delivers the answer the user gave
    /// — the completion route never carries the reminder time, so the server
    /// cannot deliver it later on the device's behalf.
    ///
    /// An *absent* decision (`nil`) is left alone: that is unknown, not
    /// "declined", and writing `enabled: false` there would silently switch off
    /// a reminder the user had already turned on in Settings.
    ///
    /// The hand-off goes through ``deliverOnboardingReminder(to:hour:minute:enabled:)``
    /// so it cannot inherit the cancellation caused by the very commit that
    /// requested it — the commit also clears the draft, so a dropped delivery
    /// here would be unrecoverable rather than merely deferred.
    private func deliverReminderChoice(ticket: UInt64) async {
        guard
            let sink = reminderSink,
            let enabled = notificationsAuthorized,
            (try? workPermit.validate(ticket)) != nil
        else { return }
        await deliverOnboardingReminder(
            to: sink,
            hour: reminderHour,
            minute: reminderMinute,
            enabled: enabled
        )
    }

    private func confirmCompletion() {
        completionState = .idle
        hasQueuedCompletion = false
        draftStore.clear()
        // Setting this flag on AppPreferences dismisses the fullScreenCover in AppRootView.
        preferences.onboardingCompleted = true
    }

    // MARK: Private — durable state

    private func applyChoicesToStores(ticket: UInt64) throws {
        try workPermit.commit(ticket) {
            preferences.readingTone = readingTone
            preferences.reminderHour = reminderHour
            preferences.reminderMinute = reminderMinute
            preferences.interestIds = Array(selectedInterestIds)
            goalStore.dailyGoalMinutes = dailyGoalMinutes
        }
    }

    func persistDraft(step: OnboardingStep, completionPending: Bool) {
        draftStore.save(
            OnboardingDraft(
                step: step,
                interestIds: Array(selectedInterestIds).sorted(),
                chapterOrder: chapterOrder,
                readingTone: readingTone.rawValue,
                dailyGoalMinutes: dailyGoalMinutes,
                reminderHour: reminderHour,
                reminderMinute: reminderMinute,
                completionPending: completionPending,
                notificationsAuthorized: notificationsAuthorized
            )
        )
    }

    private func apply(_ draft: OnboardingDraft) {
        selectedInterestIds = Set(draft.interestIds)
        chapterOrder = draft.chapterOrder
        readingTone = ReadingTone(rawValue: draft.readingTone) ?? readingTone
        if DailyGoalStore.tiers.contains(draft.dailyGoalMinutes) {
            dailyGoalMinutes = draft.dailyGoalMinutes
        }
        reminderHour = draft.reminderHour
        reminderMinute = draft.reminderMinute
        notificationsAuthorized = draft.notificationsAuthorized
        currentStep = draft.step == .completed ? .notifications : draft.step
        hasQueuedCompletion = draft.completionPending
        if draft.completionPending { completionState = .queued }
    }

    private func apply(_ progress: OnboardingServerProgress) {
        if let ids = progress.interests { selectedInterestIds = Set(ids) }
        if let raw = progress.chapterOrder { chapterOrder = ChapterOrder(rawValue: raw) ?? .summaryFirst }
        if let raw = progress.tone { readingTone = ReadingTone(rawValue: raw) ?? .direct }
        if let goal = progress.dailyGoal, DailyGoalStore.tiers.contains(goal) { dailyGoalMinutes = goal }
        if let hour = progress.reminderHour, (0...23).contains(hour) { reminderHour = hour }
        if let minute = progress.reminderMinute, (0...59).contains(minute) { reminderMinute = minute }
        if let raw = progress.step, let step = OnboardingStep(rawValue: raw), step != .completed {
            currentStep = step
        }
    }
}
