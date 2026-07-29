import Foundation
import CoreKit
import Networking
import Models
import Persistence

enum MutationDispatchOutcome: Sendable, Equatable {
    case applied
    /// Reserved for endpoint-specific server proof; no local duplicate may produce this outcome.
    case alreadyApplied
    case quarantined(MutationQuarantineReason)
}

enum MutationQuarantineReason: String, Sendable, Equatable {
    case unknownKind = "unknown_kind"
    case malformedPayload = "malformed_payload"
    case missingRequiredField = "missing_required_field"
    case ambiguousLocalDuplicate = "ambiguous_local_duplicate"
    case unsupportedPayloadVersion = "unsupported_payload_version"
    /// A dispatch failed repeatedly up to the terminal retry ceiling. The row is
    /// held (never deleted) and exposed as a quarantine count so it stops being
    /// retried forever — the terminal-error policy required by AGENTS §13.
    case terminalRetryExhausted = "terminal_retry_exhausted"
    /// The deployed backend exposes no route that could apply this mutation, so
    /// nothing was sent. The row is held and counted; it is never a no-op.
    case routeUnavailable = "route_unavailable"

    var safeCode: String { "sync.quarantine.\(rawValue)" }
}

// MARK: - Deployed-route availability

/// Whether the deployed backend serves the **entry-scoped** notebook routes.
///
/// Verified by reading the read-only backend reference at `ef6f6a7ee`:
/// `app/app/api/book/me/notebook/` contains `route.ts` and nothing else. There is
/// no `[entryId]` segment on disk, so `PATCH /book/me/notebook/{entryId}` and
/// `DELETE /book/me/notebook/{entryId}` resolve to **no handler**. The collection
/// route's own PATCH/DELETE address *highlights* only (`highlightId` in the body /
/// `?id=` in the query) and accept only `color` / `snippet` / `anchor`.
///
/// A request that can only 404 is not a write attempt. The engine therefore does
/// not send it: the journal row is quarantined (held, counted, bytes untouched)
/// and the hidden local row is restored, because an unconfirmed delete is
/// *unknown*, never *done*.
///
/// Correcting the producer paths is routed — see
/// `contracts/native-ios/v1/contract-drift-ledger.json` (`notebook.delete`,
/// `notebook.patch`). When the backend ships the entry-scoped routes, flip the
/// composition root to ``available`` in the same change. Rows refused *before*
/// that flip are quarantined — held and counted, never deleted — so that change
/// must also requeue them; quarantined rows are deliberately excluded from
/// automatic drains and will not replay on their own.
///
/// `EngagementFeature`'s notebook screen carries its own
/// `NotebookRouteAvailability` for the same fact — that copy governs the screen's
/// own writes, this one governs the drain. Both are reached in production and both
/// must be flipped together.
public struct NotebookEntryRouteAvailability: Sendable, Equatable {

    /// `true` when `PATCH`/`DELETE /book/me/notebook/{entryId}` exist server-side.
    public let entryScopedMutations: Bool

    public init(entryScopedMutations: Bool) {
        self.entryScopedMutations = entryScopedMutations
    }

    /// What the deployed backend actually serves today.
    public static let deployed = NotebookEntryRouteAvailability(entryScopedMutations: false)

    /// The world in which the entry-scoped routes exist. The single value to
    /// promote to ``deployed`` when the backend ships them.
    public static let available = NotebookEntryRouteAvailability(entryScopedMutations: true)
}

private struct StoredPayloadDecodeFailure: Error, Sendable {}

// MARK: - Dispatch extension

extension SyncEngine {

    /// Translates a ``SyncMutationSnapshot`` into an API call.
    ///
    /// Unknown or unsafe local data returns an explicit quarantine outcome.
    /// Network, authentication, and server failures continue to throw.
    func dispatchMutation(_ snapshot: SyncMutationSnapshot) async throws -> MutationDispatchOutcome {
        guard let kind = snapshot.kind else {
            return .quarantined(.unknownKind)
        }
        do {
            switch kind {
            case .progressCursor:
                return try await dispatchProgressCursor(snapshot)
            case .quizSubmit:
                // Legacy quiz payloads predate the attemptNumber contract and
                // cannot be replayed safely. Quarantine before decoding or transport.
                return .quarantined(.unsupportedPayloadVersion)
            case .notebookWrite:
                return try await dispatchNotebookWrite(snapshot)
            case .highlightWrite:
                return try await dispatchHighlightWrite(snapshot)
            case .notebookDelete:
                return try await dispatchNotebookDelete(snapshot)
            case .reviewGrade:
                return try await dispatchReviewGrade(snapshot)
            case .commitment:
                return try await dispatchCommitment(snapshot)
            case .savedToggle:
                return try await dispatchSavedToggle(snapshot)
            case .readingSession:
                return try await dispatchReadingSession(snapshot)
            case .readingSettings:
                return try await dispatchReadingSettings(snapshot)
            }
        } catch is StoredPayloadDecodeFailure {
            return .quarantined(.malformedPayload)
        }
    }

    // MARK: - Per-kind dispatch

    private func dispatchProgressCursor(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: ProgressCursorPayload.self)
        let endpoint = try Endpoints.patchBookCursor(
            bookId: payload.bookId, chapterId: payload.chapterId
        )
        let _: BookStateResponseEnvelope = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        return .applied
    }

    private func dispatchNotebookWrite(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: NotebookWritePayload.self)
        if let entryId = payload.entryId {
            // Update existing entry — refused unless the backend serves the route.
            guard notebookEntryRoutes.entryScopedMutations else {
                return .quarantined(.routeUnavailable)
            }
            let body = NotebookUpdateRequest(content: payload.content, tags: nil)
            let endpoint = try Endpoints.patchNotebookEntry(entryId: entryId, body: body)
            let _: NotebookUpdateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        } else {
            if let settled = try await settledCreateOutcome(
                snapshot: snapshot,
                localAnnotationId: payload.localAnnotationId
            ) {
                return settled
            }
            // Create new entry.
            let anchor = payload.anchor.map {
                NotebookEntryRequest.Anchor(
                    variantKey: $0.variantKey,
                    toneKey: $0.toneKey,
                    blockIndex: $0.blockIndex,
                    blockType: $0.blockType,
                    startChar: $0.startChar,
                    endChar: $0.endChar,
                    snippet: $0.snippet
                )
            }
            let request = NotebookEntryRequest(
                bookId: payload.bookId,
                chapterId: payload.chapterId,
                type: payload.type,
                content: payload.content,
                quote: payload.quote,
                color: payload.color,
                anchor: anchor
            )
            let endpoint = try Endpoints.postNotebookEntry(request)
            let response: NotebookCreateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
            try await recordConfirmedCreate(
                snapshot: snapshot,
                serverEntryId: response.entryId,
                localAnnotationId: payload.localAnnotationId
            )
        }
        return .applied
    }

    private func dispatchHighlightWrite(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: HighlightWritePayload.self)
        if let entryId = payload.entryId {
            guard notebookEntryRoutes.entryScopedMutations else {
                return .quarantined(.routeUnavailable)
            }
            let body = NotebookUpdateRequest(content: nil, tags: nil)
            let endpoint = try Endpoints.patchNotebookEntry(entryId: entryId, body: body)
            let _: NotebookUpdateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        } else {
            if let settled = try await settledCreateOutcome(
                snapshot: snapshot,
                localAnnotationId: payload.localAnnotationId
            ) {
                return settled
            }
            let anchor = NotebookEntryRequest.Anchor(
                variantKey: payload.variantKey,
                toneKey: payload.toneKey,
                blockIndex: payload.blockIndex,
                blockType: payload.blockType,
                startChar: payload.startChar,
                endChar: payload.endChar,
                snippet: payload.snippet
            )
            let request = NotebookEntryRequest(
                bookId: payload.bookId,
                chapterId: payload.chapterId,
                type: "highlight",
                content: nil,
                quote: payload.snippet,
                color: payload.color,
                anchor: anchor
            )
            let endpoint = try Endpoints.postNotebookEntry(request)
            let response: NotebookCreateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
            try await recordConfirmedCreate(
                snapshot: snapshot,
                serverEntryId: response.entryId,
                localAnnotationId: payload.localAnnotationId
            )
        }
        return .applied
    }

    private func dispatchNotebookDelete(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: NotebookDeletePayload.self)
        guard !payload.localAnnotationId.isEmpty, !payload.serverEntryId.isEmpty else {
            return .quarantined(.missingRequiredField)
        }
        guard notebookEntryRoutes.entryScopedMutations else {
            // Nothing is sent. The entry is still in the user's account, so the
            // hidden local row is restored rather than left looking deleted.
            try await store.restoreRefusedAnnotationDelete(
                localAnnotationId: payload.localAnnotationId,
                serverEntryId: payload.serverEntryId
            )
            return .quarantined(.routeUnavailable)
        }
        let endpoint = Endpoints.deleteNotebookEntry(entryId: payload.serverEntryId)
        let _: NotebookDeleteResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        try Task.checkCancellation()
        try await store.removeConfirmedAnnotationDelete(
            localAnnotationId: payload.localAnnotationId,
            serverEntryId: payload.serverEntryId
        )
        return .applied
    }

    private func dispatchReviewGrade(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: ReviewGradePayload.self)
        let endpoint = try Endpoints.gradeReviewCard(cardId: payload.cardId, rating: payload.rating)
        // Response is `{ card: FsrsCard }` — we discard it; repo pulls fresh cards later.
        struct GradeResponse: Decodable, Sendable {
            struct WrappedCard: Decodable, Sendable {
                let cardId: String
            }
            let card: WrappedCard?
        }
        let _: GradeResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        return .applied
    }

    private func dispatchCommitment(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: CommitmentPayload.self)
        if let commitmentId = payload.commitmentId {
            // Reflection/outcome update.
            guard let reflection = payload.reflection,
                  let outcome = payload.outcome else {
                return .quarantined(.missingRequiredField)
            }
            let endpoint = try Endpoints.updateCommitment(
                id: commitmentId,
                reflection: reflection,
                outcomeRawValue: outcome
            )
            struct CommitmentUpdateResponse: Decodable, Sendable {
                struct WrappedCommitment: Decodable, Sendable { let commitmentId: String? }
                let commitment: WrappedCommitment?
            }
            let _: CommitmentUpdateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        } else {
            // Create new commitment.
            guard let ifStatement = payload.ifStatement,
                  let thenStatement = payload.thenStatement,
                  let followUpDays = payload.followUpDays else {
                return .quarantined(.missingRequiredField)
            }
            let endpoint = try Endpoints.createCommitment(
                bookId: payload.bookId,
                chapterId: payload.chapterId,
                ifStatement: ifStatement,
                thenStatement: thenStatement,
                followUpDays: followUpDays
            )
            struct CommitmentCreateResponse: Decodable, Sendable {
                struct WrappedCommitment: Decodable, Sendable { let commitmentId: String? }
                let commitment: WrappedCommitment?
            }
            let _: CommitmentCreateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        }
        return .applied
    }

    private func dispatchSavedToggle(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: SavedTogglePayload.self)
        let endpoint = try Endpoints.toggleSaved(bookId: payload.bookId, saved: payload.saved)
        let _: SavedBooksResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        return .applied
    }

    private func dispatchReadingSession(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: ReadingSessionPayload.self)
        let endpoint = try Endpoints.postReadingSessionEvent(
            bookId: payload.bookId,
            deltaMs: payload.deltaMs,
            occurredAt: payload.occurredAt
        )
        // The route answers `{ readingDay, trackedMinutesToday }` and issues no
        // session id; nothing here consumes the body, so acceptance is the signal.
        struct ReadingTimeResponse: Decodable, Sendable {}
        let _: ReadingTimeResponse = try await apiClient.send(
            endpoint,
            idempotencyKey: snapshot.mutationId
        )
        return .applied
    }

    private func dispatchReadingSettings(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: ReadingSettingsPayload.self)
        // Replays the same `{ settings: {...} }` wire shape the online repository
        // sends to `PATCH /book/me/settings`. Reconstructed inline because the
        // dispatch layer must not depend on the SettingsFeature repository type.
        struct ReadingSettingsBody: Encodable, Sendable {
            struct Settings: Encodable, Sendable {
                let defaultDepth: String?
                let readingTone: String?
                let fontScale: Double?
                let audioSpeed: Double?
            }
            let settings: Settings
        }
        struct SettingsResponse: Decodable, Sendable {}
        let body = ReadingSettingsBody(
            settings: .init(
                defaultDepth: payload.defaultDepth,
                readingTone: payload.readingTone,
                fontScale: payload.fontScale,
                audioSpeed: payload.audioSpeed
            )
        )
        let endpoint = try Endpoints.updateSettings(body)
        let _: SettingsResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        return .applied
    }

    // MARK: - Confirmed-create bookkeeping

    /// Whether this create is already settled, and how — `nil` means "send it".
    ///
    /// Applied to **every** notebook create path, not just the reader's. The
    /// receipt written by ``recordConfirmedCreate(snapshot:serverEntryId:localAnnotationId:)``
    /// is keyed on the journal row, so it protects producers that keep no local
    /// annotation to reconcile against — above all `AskTheBookModel`'s
    /// "Save to Notebook", whose create carries no `localAnnotationId` at all.
    /// The annotation check that follows stays as the second, independent signal
    /// for reader rows (including rows created before receipts existed).
    private func settledCreateOutcome(
        snapshot: SyncMutationSnapshot,
        localAnnotationId: String?
    ) async throws -> MutationDispatchOutcome? {
        if let localAnnotationId, localAnnotationId.isEmpty {
            return .quarantined(.missingRequiredField)
        }
        if try await store.hasConfirmedNotebookCreate(
            mutationId: snapshot.mutationId,
            userId: snapshot.userId
        ) {
            return .applied
        }
        guard let localAnnotationId else { return nil }
        let state = try await store.annotationCreateReconciliationState(
            localAnnotationId: localAnnotationId
        )
        return state == .reconciled ? .applied : nil
    }

    /// Writes the server's create response into the local journal, and does so
    /// even while the surrounding drain is being cancelled.
    ///
    /// The moment `POST /book/me/notebook` answers, the entry EXISTS on the
    /// server. The local record of that fact is the only thing standing between
    /// the reader and a duplicate: without it the retained journal row looks like
    /// an un-sent create and the next drain pass POSTs the same entry again. The
    /// deployed backend mints a new id per POST and does not dedupe on the
    /// idempotency key at the pinned reference revision, so that second POST is a
    /// duplicate entry in the user's notebook — a real double-apply, not a
    /// harmless retry.
    ///
    /// Cancellation (sign-out, scope teardown, backgrounding) must therefore not
    /// be observed between the confirmation and the bookkeeping. The write runs in
    /// an unstructured task, which does not inherit the caller's cancellation, so
    /// the durable record is completed before the drain unwinds. This is
    /// bookkeeping of a fact the server already committed — it never grants,
    /// invents, or discards state on its own.
    private func recordConfirmedCreate(
        snapshot: SyncMutationSnapshot,
        serverEntryId: String,
        localAnnotationId: String?
    ) async throws {
        let store = self.store
        let mutationId = snapshot.mutationId
        let userId = snapshot.userId
        try await Task {
            try await store.recordConfirmedNotebookCreate(
                mutationId: mutationId,
                userId: userId,
                serverEntryId: serverEntryId,
                localAnnotationId: localAnnotationId
            )
        }.value
    }

    // MARK: - Stored-payload decoding

    private func decodeStoredPayload<Payload: Decodable>(
        _ snapshot: SyncMutationSnapshot,
        as type: Payload.Type
    ) throws -> Payload {
        do {
            return try snapshot.decodePayload(as: type)
        } catch {
            throw StoredPayloadDecodeFailure()
        }
    }
}

// MARK: - Response stubs (private to dispatch)

/// Minimal wrapper to satisfy `Decodable` for `PATCH /book/me/books/{bookId}/state`.
private struct BookStateResponseEnvelope: Decodable, Sendable {
    let state: WrappedState?
    struct WrappedState: Decodable, Sendable {
        let currentChapterId: String?
    }
}
