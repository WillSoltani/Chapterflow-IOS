import Foundation

// MARK: - Onboarding step

/// The ordered steps in the first-run onboarding flow.
public enum OnboardingStep: String, Sendable, Equatable, CaseIterable, Codable {
    case welcome
    case interests
    case readingPrefs
    case dailyGoal
    case notifications
    case completed
}

// MARK: - ChapterOrder

/// The user's preferred chapter-reading order.
///
/// Raw values match the server's `chapterOrder` field: "summary_first" | "scenarios_first".
public enum ChapterOrder: String, Sendable, CaseIterable, Codable {
    case summaryFirst = "summary_first"
    case scenariosFirst = "scenarios_first"
}

// MARK: - Server response types

/// Envelope returned by `GET /book/me/onboarding/progress`.
///
/// The deployed route (backend source inspected read-only) answers **200 with a
/// body for every authenticated user** — it never 404s. Completion truth is the
/// top-level `onboardingCompleted` flag; `progress` is only the merged echo of
/// the client's own `PATCH` bodies plus an `updatedAt` stamp, so it carries no
/// completion field of its own. The flag is optional here so an envelope that
/// omits it decodes as **unknown**, never as "not completed".
struct OnboardingGetProgressResponse: Decodable, Sendable {
    let onboardingCompleted: Bool?
    let progress: OnboardingServerProgress?
}

/// The user's persisted onboarding state from the server.
///
/// Every field is optional: the server stores the merged client body verbatim,
/// so a resumed record may contain any subset of the answers, and a future
/// server version may add or drop keys without breaking the resume path.
public struct OnboardingServerProgress: Decodable, Sendable {
    public let step: String?
    /// Legacy/possible-future completion echo inside the progress blob. The
    /// authoritative signal is ``OnboardingRemoteState/isCompleted``; this is
    /// honoured only as an additional positive signal, never as a denial.
    public let completed: Bool?
    public let interests: [String]?
    /// Chapter-order preference: "summary_first" | "scenarios_first".
    public let chapterOrder: String?
    /// Teaching tone identifier.
    public let tone: String?
    /// Daily reading goal in minutes. One of 10 | 20 | 30.
    public let dailyGoal: Int?
    public let reminderHour: Int?
    public let reminderMinute: Int?

    public init(
        step: String? = nil,
        completed: Bool? = nil,
        interests: [String]? = nil,
        chapterOrder: String? = nil,
        tone: String? = nil,
        dailyGoal: Int? = nil,
        reminderHour: Int? = nil,
        reminderMinute: Int? = nil
    ) {
        self.step = step
        self.completed = completed
        self.interests = interests
        self.chapterOrder = chapterOrder
        self.tone = tone
        self.dailyGoal = dailyGoal
        self.reminderHour = reminderHour
        self.reminderMinute = reminderMinute
    }
}

// MARK: - Remote state

/// What the server knows about this account's onboarding.
///
/// `isCompleted == nil` means the server did not state a completion verdict.
/// Unknown is not "incomplete": the caller must not re-run a completed flow and
/// must not discard a durable local pending-completion record on the strength of
/// an absent field.
public struct OnboardingRemoteState: Sendable {
    /// Server-authoritative completion, or `nil` when the server did not say.
    public let isCompleted: Bool?
    /// The resumable answer snapshot, when the server holds one.
    public let progress: OnboardingServerProgress?

    public init(isCompleted: Bool?, progress: OnboardingServerProgress?) {
        self.isCompleted = isCompleted
        self.progress = progress
    }

    /// The state used when the server holds nothing for this account.
    public static let unknown = OnboardingRemoteState(isCompleted: nil, progress: nil)

    /// `true` only when a positive completion signal is present. An absent
    /// verdict and an explicit `false` both answer `false`.
    public var provesCompletion: Bool {
        isCompleted == true || progress?.completed == true
    }
}

/// Acknowledgment response from POST progress and POST complete endpoints.
/// The server may return additional fields; we only need to confirm decode success.
struct OnboardingAckResponse: Decodable, Sendable {
    // Tolerant: unknown fields are ignored by Swift Codable synthesis.
}
