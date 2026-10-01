import Foundation
import CoreKit
import Models

// MARK: - Mutation errors

/// A notebook write the app deliberately did **not** attempt.
///
/// The deployed collection route (`app/app/api/book/me/notebook/route.ts:192-253`)
/// serves POST, PATCH and DELETE — but all three address the HIGHLIGHT table
/// only, and PATCH applies only `color` / `snippet` / `anchor`
/// (`notebook-highlights-core.ts:208-221`). A note's text, a note's tags, and a
/// delete aimed at a derived note/bookmark/commitment entry therefore have no
/// server-side representation at all. Those writes are refused before transport
/// rather than sent to produce a certain 400/404.
public enum NotebookMutationError: Error, Equatable, LocalizedError {
    /// The deployed contract cannot express this mutation, so the request was
    /// never sent. The user's text is retained on device and the intent is held
    /// in the outbox; nothing was discarded and nothing was saved.
    case unsupportedByDeployedAPI

    public var errorDescription: String? {
        switch self {
        case .unsupportedByDeployedAPI:
            return "This change can't be saved to your account yet. It's kept on this device."
        }
    }
}

// MARK: - Pending mutation types

/// Kinds of notebook mutations queued for offline sync.
enum PendingMutationKind: String, Codable {
    case editEntry
    case deleteEntry
    case savedToggle
}

/// A notebook mutation queued while offline. Stored as JSON in CachedKeyValue.
///
/// `attemptCount` / `lastFailureCode` are optional so rows written by an earlier
/// build decode unchanged (a missing key reads as `nil`, never a decode failure
/// that would drop the user's queued text).
struct PendingNotebookMutation: Codable, Sendable, Identifiable {
    let id: String
    let kind: PendingMutationKind
    let entryId: String?
    let bookId: String?
    let updateContent: String?
    let updateTags: [String]?
    let savedValue: Bool?
    let createdAt: Date
    var attemptCount: Int?
    var lastFailureCode: String?

    /// Attempts after which the row stops being retried. It is still RETAINED and
    /// counted — held, never deleted, mirroring the SyncEngine terminal policy.
    static let retryCeiling = 5

    var attempts: Int { attemptCount ?? 0 }
    var isBlocked: Bool { attempts >= Self.retryCeiling }

    /// A row blocked because the deployed contract cannot express it. Retrying
    /// cannot help, so it is parked at the ceiling immediately instead of burning
    /// `retryCeiling` guaranteed-4xx requests, and no retry affordance is offered.
    ///
    /// The legacy code is still recognised: rows queued by the WP-NOTE-02 build
    /// carry `route_unavailable`, and a durable row must not gain a retry
    /// affordance for a refusal that is still terminal.
    var isBlockedByContract: Bool {
        lastFailureCode == NotebookFailureCode.unrepresentable
            || lastFailureCode == NotebookFailureCode.legacyRouteUnavailable
    }

    func recordingFailure(_ code: String) -> PendingNotebookMutation {
        var copy = self
        copy.attemptCount = attempts + 1
        copy.lastFailureCode = code
        return copy
    }

    /// Park the row at the terminal ceiling without spending attempts on it.
    func blockedTerminally(_ code: String) -> PendingNotebookMutation {
        var copy = self
        copy.attemptCount = Self.retryCeiling
        copy.lastFailureCode = code
        return copy
    }

    /// Clear the attempt history so a user-initiated retry can run again. Only
    /// meaningful for rows whose failure was transient.
    func rearmedForRetry() -> PendingNotebookMutation {
        var copy = self
        copy.attemptCount = 0
        return copy
    }
}

// MARK: - Cache keys

/// Every durable notebook key is account-scoped. A cache row written for account
/// A is unreachable from account B's namespace, so a sign-out/sign-in can never
/// show one reader another reader's notes (CF-023).
enum NotebookCacheKey {
    static func entries(_ accountId: String) -> String { "notebook.entries.\(accountId)" }
    static func savedBookIds(_ accountId: String) -> String { "notebook.savedBookIds.\(accountId)" }
    static func pendingMutations(_ accountId: String) -> String {
        "notebook.pendingMutations.\(accountId)"
    }
}

// MARK: - Failure codes

/// Closed, privacy-safe failure codes recorded against a retained mutation.
/// User content, tokens, and server messages never enter these strings.
enum NotebookFailureCode {
    /// The deployed contract has no representation for this mutation.
    static let unrepresentable = "notebook.failure.unrepresentable_on_deployed_contract"
    /// What WP-NOTE-02 wrote for the same terminal refusal, on the since-corrected
    /// premise that the collection route served no mutations at all. Retained for
    /// rows already on disk; never written again.
    static let legacyRouteUnavailable = "notebook.failure.route_unavailable"
    static let unknown = "notebook.failure.unknown"
}

// MARK: - Local overlay

extension NotebookEntry {
    /// A copy showing text the reader typed but the server has not accepted.
    ///
    /// `updatedAt` is deliberately left alone: the timestamp describes the last
    /// *server* state, and bumping it here would dress an unsaved edit up as a
    /// fresh save. The unsaved marker comes from the outbox, not from this value.
    func replacingContent(_ content: String, tags: [String]? = nil) -> NotebookEntry {
        NotebookEntry(
            entryId: entryId,
            bookId: bookId,
            chapterId: chapterId,
            type: type,
            content: content,
            quote: quote,
            createdAt: createdAt,
            updatedAt: updatedAt,
            bookTitle: bookTitle,
            chapterTitle: chapterTitle,
            chapterNumber: chapterNumber,
            tags: tags ?? self.tags
        )
    }
}

func notebookFailureCode(for error: Error) -> String {
    if let mutationError = error as? NotebookMutationError {
        switch mutationError {
        case .unsupportedByDeployedAPI: return NotebookFailureCode.unrepresentable
        }
    }
    guard let appError = error as? AppError else { return NotebookFailureCode.unknown }
    switch appError {
    case .offline: return "notebook.failure.offline"
    case .unauthenticated, .reauthRequired: return "notebook.failure.authentication"
    case .forbidden: return "notebook.failure.forbidden"
    case .notFound: return "notebook.failure.not_found"
    case .rateLimited: return "notebook.failure.rate_limited"
    case .invalidInput: return "notebook.failure.invalid_input"
    // A typed 403 (`chapter_locked`, …) was `.forbidden` before W2-AI-ASK.
    case .server(_, _, _, .forbidden?): return "notebook.failure.forbidden"
    case .server: return "notebook.failure.server"
    case .decoding: return "notebook.failure.response_decoding"
    case .verifierUnavailable: return "notebook.failure.verifier_unavailable"
    }
}
