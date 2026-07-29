import Foundation
import CoreKit
import Models

// MARK: - Deployed-route availability

/// Which notebook mutation routes the **deployed** backend can actually serve.
///
/// Verified by reading the deployed backend reference at `ef6f6a7ee`:
/// `app/app/api/book/me/notebook/` contains `route.ts` and nothing else. There is
/// no `[entryId]` segment on disk, so `PATCH /book/me/notebook/{entryId}` and
/// `DELETE /book/me/notebook/{entryId}` resolve to **no handler**. The collection
/// route's own PATCH/DELETE only address *highlights* (`highlightId` in the body /
/// `?id=`) and only accept `color` / `snippet` / `anchor` — they cannot apply a
/// note's `content` or `tags` at all.
///
/// A request that can only 404 is not a write attempt, it is a lie with latency.
/// So the client does not send it: it fails closed, keeps the reader's text in the
/// durable outbox, and reports the refusal so the designed treatment renders. See
/// `contracts/native-ios/v1/contract-drift-ledger.json` (`notebook.patch`,
/// `notebook.delete`).
///
/// When the backend ships the entry-scoped routes, flip ``deployed`` to
/// ``entryRoutesAvailable`` in the *same* change and the queued rows replay through
/// the ordinary drain path.
public struct NotebookRouteAvailability: Sendable, Equatable {

    /// `true` when `PATCH`/`DELETE /book/me/notebook/{entryId}` exist server-side.
    public let entryScopedMutations: Bool

    public init(entryScopedMutations: Bool) {
        self.entryScopedMutations = entryScopedMutations
    }

    /// What the deployed backend actually serves today.
    public static let deployed = NotebookRouteAvailability(entryScopedMutations: false)

    /// The world in which the entry-scoped routes exist. Used to exercise the
    /// generic replay/retention machinery, and the single value to promote to
    /// ``deployed`` when the backend ships those routes.
    public static let entryRoutesAvailable = NotebookRouteAvailability(entryScopedMutations: true)
}

// MARK: - Mutation errors

/// A notebook write the app deliberately did **not** attempt.
public enum NotebookMutationError: Error, Equatable, LocalizedError {
    /// The deployed API exposes no route that could apply this mutation, so the
    /// request was never sent. The user's text is retained on device and the
    /// intent is held in the outbox; nothing was discarded and nothing was saved.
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

    /// A row blocked because no deployed route can ever apply it. Retrying it
    /// cannot help, so it is parked at the ceiling immediately instead of burning
    /// `retryCeiling` guaranteed-404 requests, and no retry affordance is offered.
    var isBlockedByContract: Bool {
        lastFailureCode == NotebookFailureCode.routeUnavailable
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
    static let routeUnavailable = "notebook.failure.route_unavailable"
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
        case .unsupportedByDeployedAPI: return NotebookFailureCode.routeUnavailable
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
    case .server: return "notebook.failure.server"
    case .decoding: return "notebook.failure.response_decoding"
    case .verifierUnavailable: return "notebook.failure.verifier_unavailable"
    }
}
