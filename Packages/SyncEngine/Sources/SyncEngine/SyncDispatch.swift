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
    /// The stored value cannot be expressed in the deployed contract at all
    /// (e.g. a reading increment outside the accepted 1…3_600_000 ms range).
    /// Retrying cannot succeed, so the row is held and surfaced, never deleted.
    case unrepresentableOnDeployedContract = "unrepresentable_on_deployed_contract"

    var safeCode: String { "sync.quarantine.\(rawValue)" }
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
        if payload.entryId != nil {
            // Note/bookmark text edit. `PATCH /book/me/notebook` updates a
            // HIGHLIGHT's color/snippet/anchor only and rejects a body carrying
            // none of them (notebook-highlights-core.ts:208-221); no deployed
            // route updates a note's content or tags. Refusing here keeps a
            // guaranteed-400 request off the wire; the row is held and counted,
            // never reported as applied.
            throw NotebookContractError.unsupportedUpdateFields
        } else {
            if let localAnnotationID = payload.localAnnotationId {
                guard !localAnnotationID.isEmpty else {
                    return .quarantined(.missingRequiredField)
                }
                let state = try await store.annotationCreateReconciliationState(
                    localAnnotationId: localAnnotationID
                )
                if state == .reconciled {
                    return .applied
                }
            }
            // Create new entry. `POST /book/me/notebook` creates HIGHLIGHTS only
            // (notebook-highlights-core.ts:178-185 rejects any other `type` with
            // 400 unsupported_type), so a note/bookmark create is refused before
            // transport and the row is held for the backend create route this
            // needs. See the WP-CONTRACT-02 drift ledger, notebook.post.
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
                chapterNumber: nil,
                type: payload.type,
                content: payload.content,
                snippet: payload.quote,
                color: payload.color,
                anchor: anchor
            )
            let endpoint = try Endpoints.postNotebookEntry(request)
            let response: NotebookCreateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
            try Task.checkCancellation()
            if let localAnnotationID = payload.localAnnotationId {
                try await store.reconcileAnnotationCreate(
                    localAnnotationId: localAnnotationID,
                    serverEntryId: response.highlightId,
                    userId: snapshot.userId
                )
            }
        }
        return .applied
    }

    private func dispatchHighlightWrite(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: HighlightWritePayload.self)
        if let entryId = payload.entryId {
            // The deployed PATCH applies color / snippet / anchor keyed by a
            // body `highlightId`. The previous empty `{ content: nil, tags: nil }`
            // body carried nothing the route could apply and was rejected with
            // 400 invalid_input, so a highlight recolour never reached the server.
            let body = NotebookUpdateRequest(
                color: payload.color,
                snippet: payload.snippet,
                anchor: NotebookEntryRequest.Anchor(
                    variantKey: payload.variantKey,
                    toneKey: payload.toneKey,
                    blockIndex: payload.blockIndex,
                    blockType: payload.blockType,
                    startChar: payload.startChar,
                    endChar: payload.endChar,
                    snippet: payload.snippet
                )
            )
            let endpoint = try Endpoints.patchNotebookEntry(entryId: entryId, body: body)
            let _: NotebookUpdateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        } else {
            if let localAnnotationID = payload.localAnnotationId {
                guard !localAnnotationID.isEmpty else {
                    return .quarantined(.missingRequiredField)
                }
                let state = try await store.annotationCreateReconciliationState(
                    localAnnotationId: localAnnotationID
                )
                if state == .reconciled {
                    return .applied
                }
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
            // `chapterNumber` is the one deployed create field the native
            // annotation journal does not carry: `HighlightWritePayload` stores
            // the opaque string `chapterId` ("ch-ah-1"), which is not derivable
            // into the integer the route requires
            // (notebook-highlights-core.ts:156-161). The create is refused before
            // transport and the row stays queued and replayable — see the
            // notebook.post entry in the WP-CONTRACT-02 drift ledger.
            let request = NotebookEntryRequest(
                bookId: payload.bookId,
                chapterId: payload.chapterId,
                chapterNumber: nil,
                type: "highlight",
                content: nil,
                snippet: payload.snippet,
                color: payload.color,
                anchor: anchor
            )
            let endpoint = try Endpoints.postNotebookEntry(request)
            let response: NotebookCreateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
            try Task.checkCancellation()
            if let localAnnotationID = payload.localAnnotationId {
                try await store.reconcileAnnotationCreate(
                    localAnnotationId: localAnnotationID,
                    serverEntryId: response.highlightId,
                    userId: snapshot.userId
                )
            }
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
        // A row without a measured increment predates the deltaMs contract. The
        // deployed validator rejects it (400 invalid_input) and there is no
        // truthful duration to substitute, so hold it in quarantine rather than
        // replay invented reading time or drop the row as a silent success.
        guard let deltaMs = payload.deltaMs else {
            return .quarantined(.missingRequiredField)
        }
        let endpoint: Endpoint
        do {
            endpoint = try Endpoints.postReadingSessionEvent(
                event: payload.event,
                bookId: payload.bookId,
                chapterId: payload.chapterId,
                sessionId: payload.sessionId,
                increment: ReadingSessionIncrement(
                    deltaMs: deltaMs, occurredAt: payload.occurredAt
                )
            )
        } catch is ReadingSessionContractError {
            // Outside the deployed 1…3_600_000 range: unrepresentable, not transient.
            return .quarantined(.unrepresentableOnDeployedContract)
        }
        let _: ReadingSessionAcceptedResponse = try await apiClient.send(
            endpoint, idempotencyKey: snapshot.mutationId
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
