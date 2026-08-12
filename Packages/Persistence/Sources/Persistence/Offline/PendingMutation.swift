import Foundation
import SwiftData

// MARK: - MutationKind

/// The type of an offline write queued in the outbox.
///
/// Every case corresponds to a specific backend endpoint the SyncEngine
/// (P3.4) will call when connectivity is restored. Payloads are replayed
/// verbatim, so they must round-trip losslessly through JSON.
public enum MutationKind: String, Sendable, CaseIterable {
    /// Update the user's current-chapter cursor (`PATCH /book/me/progress/{bookId}`).
    case progressCursor
    /// Submit a quiz to the server for grading (`POST .../quiz/submit`).
    case quizSubmit
    /// Create or update a notebook entry (`POST/PATCH /book/me/notebook`).
    case notebookWrite
    /// Create or update a reader highlight (`POST/PATCH /book/me/notebook`).
    case highlightWrite
    /// Delete a notebook-backed annotation (`DELETE /book/me/notebook/{entryId}`).
    case notebookDelete
    /// Submit an FSRS review grade (`POST /book/me/reviews/{cardId}`).
    case reviewGrade
    /// Create or update a commitment (`POST/PATCH /book/me/commitments`).
    case commitment
    /// Toggle saved/unsaved state for a book (`PATCH /book/me/books/{bookId}/saved`).
    case savedToggle
    /// Log a completed reading session (`POST /book/me/sessions`).
    case readingSession
    /// One measured LISTENING increment the server has not accepted
    /// (`POST /book/me/reading-sessions`, audio wire body).
    ///
    /// Distinct from ``readingSession`` because the audio body is keyed by
    /// chapter NUMBER and carries `source: "audio"`, which the reading payload
    /// (chapter *id*) cannot express — replaying a listening row through the
    /// reading shape would mislabel the increment's correlation context.
    ///
    /// No schema migration accompanies this case: ``PendingMutation`` stores the
    /// kind as a raw `String` column, so an older store simply never contains
    /// this value, and a store written here is readable by an older build (the
    /// row decodes to `kind == nil` and is quarantined as `unknown_kind` —
    /// held and surfaced, never deleted).
    case listeningSession
    /// Persist the user's reading preferences (`PATCH /book/me/settings`).
    ///
    /// Last-write-wins per account: each preference edit appends a fresh-UUID row
    /// (like `progressCursor`) and the account-wide `settings` causal stream drains
    /// them in `createdAt` order, so an offline or failed settings PATCH is retried
    /// later rather than silently discarded — and no row is overwritten while a
    /// concurrent drain holds it inflight.
    case readingSettings
    /// Place or lift a block on another user (`POST`/`DELETE /book/me/blocks`).
    ///
    /// A block is durable user work, not a local hide: the acting user asked for
    /// it once, and it must still be owed after a kill, a relaunch, or a week
    /// offline. Block and unblock share one kind so that both land in the same
    /// per-target causal stream and can never be applied out of order.
    ///
    /// Like ``listeningSession``, no schema migration accompanies this case —
    /// the kind is a raw `String` column, so an older build reads a row written
    /// here as `kind == nil` and quarantines it (held and surfaced, never
    /// deleted, never reported as applied).
    case safetyBlock
    /// Submit a moderation report (`POST /book/moderation/reports`).
    ///
    /// Durable for the same reason: a report made on a train must still be sent
    /// when the tunnel ends, and the reporting user must never be told it was
    /// received before the server says so.
    case safetyReport
}

// MARK: - MutationStatus

/// Lifecycle state of a ``PendingMutation`` outbox entry.
public enum MutationStatus: String, Sendable, CaseIterable {
    /// Waiting to be processed.
    case pending
    /// Currently being uploaded by the SyncEngine.
    case inflight
    /// Upload failed; will be retried after backoff.
    case failed
    /// The stored mutation cannot be safely dispatched without operator recovery.
    case quarantined
}

// MARK: - PendingMutation

/// A durable offline write queued for replay when connectivity is restored.
///
/// The `payloadJSON` contains all data needed by the SyncEngine to reconstruct
/// and execute the corresponding API call. Payloads must round-trip losslessly —
/// they are replayed verbatim; the SyncEngine never re-derives them from local state.
///
/// **Quiz submissions** are stored here as `quizSubmit` entries. The corresponding
/// ``CachedQuizState`` remains in `.pendingGrading` status until the server response
/// arrives — grading never happens client-side.
@Model
public final class PendingMutation {
    @Attribute(.unique) public var mutationId: String
    public var userId: String
    /// Raw value of ``MutationKind``.
    public var kindRaw: String
    /// JSON-encoded payload — replayed verbatim by the SyncEngine.
    public var payloadJSON: String
    public var createdAt: Date
    public var attemptCount: Int
    public var lastError: String?
    /// Raw value of ``MutationStatus``.
    public var statusRaw: String

    public init(
        mutationId: String = UUID().uuidString,
        userId: String,
        kindRaw: String,
        payloadJSON: String,
        createdAt: Date = Date(),
        attemptCount: Int = 0,
        lastError: String? = nil,
        statusRaw: String = MutationStatus.pending.rawValue
    ) {
        self.mutationId = mutationId
        self.userId = userId
        self.kindRaw = kindRaw
        self.payloadJSON = payloadJSON
        self.createdAt = createdAt
        self.attemptCount = attemptCount
        self.lastError = lastError
        self.statusRaw = statusRaw
    }
}

// MARK: - Typed accessors

extension PendingMutation {
    /// Typed mutation kind. `nil` for any future unrecognised kind value.
    public var kind: MutationKind? {
        MutationKind(rawValue: kindRaw)
    }

    /// Typed mutation status. Defaults to `.pending` for unrecognised values.
    public var status: MutationStatus {
        MutationStatus(rawValue: statusRaw) ?? .pending
    }

    /// Convenience factory that encodes a `Codable` payload and queues the mutation.
    public static func make<P: Encodable>(
        mutationId: String = UUID().uuidString,
        userId: String,
        kind: MutationKind,
        payload: P,
        createdAt: Date = Date()
    ) throws -> PendingMutation {
        let data = try JSONEncoder().encode(payload)
        return PendingMutation(
            mutationId: mutationId,
            userId: userId,
            kindRaw: kind.rawValue,
            payloadJSON: String(bytes: data, encoding: .utf8) ?? "",
            createdAt: createdAt
        )
    }

    /// Decodes the stored payload as the given `Decodable` type.
    public func decodePayload<P: Decodable>(as type: P.Type) throws -> P {
        try JSONDecoder().decode(type, from: Data(payloadJSON.utf8))
    }
}
