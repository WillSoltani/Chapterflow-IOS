import Foundation
import Persistence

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
public struct OnboardingDraft: Codable, Sendable, Equatable {

    /// Bumped whenever the stored shape changes incompatibly. A draft written by
    /// a newer or unknown schema is ignored rather than misread.
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var step: OnboardingStep
    public var interestIds: [String]
    public var chapterOrder: ChapterOrder
    public var readingTone: String
    public var dailyGoalMinutes: Int
    public var reminderHour: Int
    public var reminderMinute: Int
    public var completionPending: Bool

    public init(
        schemaVersion: Int = OnboardingDraft.currentSchemaVersion,
        step: OnboardingStep,
        interestIds: [String],
        chapterOrder: ChapterOrder,
        readingTone: String,
        dailyGoalMinutes: Int,
        reminderHour: Int,
        reminderMinute: Int,
        completionPending: Bool = false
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
/// step rather than resuming from a half-understood record.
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
        guard draft.schemaVersion == OnboardingDraft.currentSchemaVersion else { return nil }
        return draft
    }

    /// Persists `draft`. A failed encode leaves the previous record untouched.
    public func save(_ draft: OnboardingDraft) {
        try? store.set(draft, forKey: Self.storageKey)
    }

    /// Removes the draft. Called only once the server has confirmed completion.
    public func clear() {
        store.removeValue(forKey: Self.storageKey)
    }
}
