import Foundation
import Persistence
import Networking

// MARK: - OnboardingDraft

/// The durable, account-scoped record of an in-progress onboarding run.
///
/// The draft is written **before** every network call so an interruption — a
/// background, a kill, a relaunch, a flat network — resumes the user where they
/// left off with the answers they already gave, instead of restarting the flow
/// or silently discarding a choice.
///
/// `completionPending` records that the user finished the flow but the
/// server-authoritative `POST /complete` has not been acknowledged yet. It is a
/// *queued write*, never a completion grant: the flag exists so the pending
/// write can be replayed, and it is cleared only by a confirmed server write.
///
/// `notificationsAuthorized` records the answer to the reminder question. It
/// lives here because **no other store keeps it**: the deployed
/// `POST /book/me/onboarding/complete` route reads motivation, interests, tone,
/// dailyGoal, chapterOrder, starterShelf, firstQuizScore and timezone, and never
/// reads `reminderHour`/`reminderMinute` — so a reminder answer that does not
/// reach ``OnboardingReminderSink`` on this device is lost, not merely delayed.
public struct OnboardingDraft: Codable, Sendable, Equatable {

    /// Bumped whenever the stored shape changes. A draft written by a *newer*
    /// schema is ignored rather than misread; a draft written by a supported
    /// older schema is migrated on read (see ``minimumSupportedSchemaVersion``).
    ///
    /// - v1: original shape.
    /// - v2: adds `notificationsAuthorized`.
    public static let currentSchemaVersion = 2

    /// The oldest schema this build can still read. v1 differs from v2 only by
    /// an added optional field, so a v1 record decodes as "no notification
    /// decision recorded" — which is exactly what it means. Rejecting it instead
    /// would discard an in-progress run on upgrade.
    public static let minimumSupportedSchemaVersion = 1

    public var schemaVersion: Int
    public var step: OnboardingStep
    public var interestIds: [String]
    public var chapterOrder: ChapterOrder
    public var readingTone: String
    public var dailyGoalMinutes: Int
    public var reminderHour: Int
    public var reminderMinute: Int
    public var completionPending: Bool

    /// The user's answer to the notification-permission question, or `nil` when
    /// they have not answered it. `nil` is *unknown*, never "declined": a replay
    /// that finds `nil` must leave the reminder schedule untouched rather than
    /// switch off a reminder the user turned on elsewhere.
    public var notificationsAuthorized: Bool?

    public init(
        schemaVersion: Int = OnboardingDraft.currentSchemaVersion,
        step: OnboardingStep,
        interestIds: [String],
        chapterOrder: ChapterOrder,
        readingTone: String,
        dailyGoalMinutes: Int,
        reminderHour: Int,
        reminderMinute: Int,
        completionPending: Bool = false,
        notificationsAuthorized: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.step = step
        self.interestIds = interestIds
        self.chapterOrder = chapterOrder
        self.readingTone = readingTone
        self.dailyGoalMinutes = dailyGoalMinutes
        self.reminderHour = reminderHour
        self.reminderMinute = reminderMinute
        self.completionPending = completionPending
        self.notificationsAuthorized = notificationsAuthorized
    }
}

// MARK: - OnboardingDraftStore

/// Reads and writes ``OnboardingDraft`` in the caller-supplied ``KeyValueStore``.
///
/// The store carries no namespace of its own: it inherits the account-scoped key
/// prefix of the `KeyValueStore` handed to it at the composition root, so account
/// A's draft is unreachable from account B's session and from guest state.
///
/// A value that cannot be decoded, or that was written by an unsupported schema
/// version, reads back as `nil` — the flow then starts honestly from the first
/// step rather than resuming from a half-understood record. A record from a
/// *supported older* schema is migrated forward instead of discarded, so an
/// app upgrade mid-run does not throw the user's answers away.
public struct OnboardingDraftStore {
    static let storageKey = "onboarding.draft"

    private let store: KeyValueStore

    public init(store: KeyValueStore) {
        self.store = store
    }

    /// The stored draft, or `nil` when absent, corrupt, or from an unsupported schema.
    public func load() -> OnboardingDraft? {
        guard let draft = store.value(OnboardingDraft.self, forKey: Self.storageKey) else {
            return nil
        }
        guard
            draft.schemaVersion >= OnboardingDraft.minimumSupportedSchemaVersion,
            draft.schemaVersion <= OnboardingDraft.currentSchemaVersion
        else { return nil }
        // Every field added since `minimumSupportedSchemaVersion` is optional and
        // decodes as `nil`, which is the honest reading of "the older writer did
        // not record this". Stamp the record forward so the next save is canonical.
        var migrated = draft
        migrated.schemaVersion = OnboardingDraft.currentSchemaVersion
        return migrated
    }

    /// Persists `draft`. A failed encode leaves the previous record untouched.
    public func save(_ draft: OnboardingDraft) {
        try? store.set(draft, forKey: Self.storageKey)
    }

    /// Drops the answer from a completion still queued, as the flow hands it
    /// over itself. The replay then finds no decision and leaves the reminder
    /// and push settings as they are, so a choice the reader has changed in
    /// Settings since is never undone by a later launch.
    func clearDeliveredReminderAnswer() {
        guard var draft = load(), draft.completionPending else { return }
        draft.notificationsAuthorized = nil
        save(draft)
    }

    /// Removes the draft. Called only once the server has confirmed completion.
    public func clear() {
        store.removeValue(forKey: Self.storageKey)
    }
}

// MARK: - Confirmed Terms and Conduct acceptance (NL-app-store-submission-09)

/// This account's record that the server confirmed its Terms of Service and Code
/// of Conduct acceptance, so the first-run gate is not asked again after a
/// relaunch or an offline resume.
///
/// Written only after a `200` from `GET` or `POST /book/me/terms` reporting both
/// documents not required, and only while the session's work permit is valid.
/// It lives beside the draft, in the same account-scoped ``KeyValueStore``, under
/// its own key: completing onboarding clears the draft, not this record, and
/// another account or guest state can never read it.
struct OnboardingTermsAcceptanceRecord: Codable, Sendable, Equatable {
    /// The `currentTermsVersion` of the confirming status, when it named one.
    var termsVersion: String?
}

extension OnboardingDraftStore {
    static let termsAcceptanceKey = "onboarding.termsAcceptance"

    /// `true` when this account has a confirmed acceptance on record.
    var hasConfirmedTermsAcceptance: Bool {
        store.value(OnboardingTermsAcceptanceRecord.self, forKey: Self.termsAcceptanceKey) != nil
    }

    /// Records a server-confirmed acceptance. A failed encode records nothing,
    /// so the gate asks again rather than assuming.
    func recordConfirmedTermsAcceptance(version: String?) {
        try? store.set(OnboardingTermsAcceptanceRecord(termsVersion: version), forKey: Self.termsAcceptanceKey)
    }
}

// MARK: - Request bodies

extension OnboardingModel {
    func progressBody(step: OnboardingStep) -> OnboardingProgressBody {
        OnboardingProgressBody(
            step: step.rawValue,
            interests: Array(selectedInterestIds),
            chapterOrder: chapterOrder.rawValue,
            tone: readingTone.rawValue,
            dailyGoal: dailyGoalMinutes,
            reminderHour: reminderHour,
            reminderMinute: reminderMinute
        )
    }

    func completeBody() -> OnboardingCompleteBody {
        OnboardingCompleteBody(
            interests: Array(selectedInterestIds),
            chapterOrder: chapterOrder.rawValue,
            tone: readingTone.rawValue,
            dailyGoal: dailyGoalMinutes,
            reminderHour: reminderHour,
            reminderMinute: reminderMinute
        )
    }
}

// MARK: - What the account has confirmed (CR2-07)

/// The answers a progress PATCH carries, compared as values (topics as a set).
struct OnboardingAnswers: Equatable, Sendable {
    let interests: Set<String>
    let chapterOrder: String?
    let tone: String?
    let dailyGoal: Int?
    let reminderHour: Int?
    let reminderMinute: Int?

    init(_ body: OnboardingProgressBody) {
        interests = Set(body.interests ?? [])
        chapterOrder = body.chapterOrder
        tone = body.tone
        dailyGoal = body.dailyGoal
        reminderHour = body.reminderHour
        reminderMinute = body.reminderMinute
    }
}

extension OnboardingModel {
    /// `true` only when this process's latest progress PATCH returned 2xx and
    /// no answer changed after that PATCH was built. A failed, cancelled or
    /// absent PATCH (a relaunch included) is `false`: the answers are then on
    /// this device and reach the account when setup completes. Never stored.
    var answersConfirmedByAccount: Bool {
        guard let confirmed = confirmedProgressAnswers else { return false }
        return confirmed == OnboardingAnswers(progressBody(step: currentStep))
    }
}

// MARK: - Back (CR2-08)

extension OnboardingModel {
    /// The step Back returns to; `nil` where there is no Back (the value props,
    /// the agreement and the shelf).
    static func stepBefore(_ step: OnboardingStep) -> OnboardingStep? {
        switch step {
        case .interests: .welcome
        case .readingPrefs: .interests
        case .dailyGoal: .readingPrefs
        case .notifications: .dailyGoal
        case .welcome, .completed: nil
        }
    }

    /// Whether Back can act now: an answering step, nothing in flight (a
    /// progress or completion write, the server reconcile, the terms gate), and
    /// no completion write owed. A progress PATCH refuses Back for its whole
    /// flight through ``isWritingProgress``, whatever else clears ``isLoading``.
    var canGoBack: Bool {
        Self.stepBefore(currentStep) != nil
            && !isWritingProgress
            && !isLoading
            && !completionState.isSaving
            && !hasQueuedCompletion
            && !termsGate.holdsFlow
    }

    /// Back: returns one answering step, keeping every answer. The draft is
    /// written at the earlier step before the step changes, and no request is
    /// sent. Refused (returns `false`) whenever ``canGoBack`` is `false`, so no
    /// write is in flight that could move the step after it.
    @discardableResult
    func goBack() -> Bool {
        guard canGoBack, let earlier = Self.stepBefore(currentStep),
              let ticket = try? workPermit.begin() else { return false }
        do {
            try workPermit.commit(ticket) {
                persistDraft(step: earlier, completionPending: false)
                currentStep = earlier
            }
        } catch {
            return false
        }
        return true
    }
}
