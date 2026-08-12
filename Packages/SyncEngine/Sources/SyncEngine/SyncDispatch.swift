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
    /// The stored value cannot be expressed in the deployed contract at all —
    /// a note's text (no deployed update route), a create with no derivable
    /// integer `chapterNumber`, or a reading increment outside the accepted
    /// 1…3_600_000 ms range. Retrying cannot succeed, so nothing is sent and the
    /// row is held and surfaced, never deleted.
    ///
    /// This replaced WP-NOTE-02's `route_unavailable`, which was raised on the
    /// premise that `/book/me/notebook` has no mutation routes at all. It does:
    /// the deployed collection route serves POST/PATCH/DELETE
    /// (`app/app/api/book/me/notebook/route.ts:192-253`), so refusal is now
    /// scoped to payloads that route genuinely cannot represent.
    case unrepresentableOnDeployedContract = "unrepresentable_on_deployed_contract"

    var safeCode: String { "sync.quarantine.\(rawValue)" }
}

private struct StoredPayloadDecodeFailure: Error, Sendable {}

/// A view of the stored payload blob that reads ONLY the integer chapter the
/// deployed notebook-create route requires
/// (`notebook-highlights-core.ts:156-161` — `requireChapterNumber` answers 400
/// `invalid_input` for an absent or non-integer value).
///
/// `HighlightWritePayload` / `NotebookWritePayload` live in Packages/Persistence
/// and do not declare `chapterNumber` yet; adding it is the routed fix recorded
/// in the drift ledger under `notebook.post`. Reading the key off the stored
/// JSON rather than off the typed payload means a row written by the fixed
/// producer dispatches correctly with no further SyncEngine change, while every
/// row written today resolves to `nil` and is refused before transport.
private struct StoredChapterNumber: Decodable, Sendable {
    let chapterNumber: Int?
}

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
            case .listeningSession:
                return try await dispatchListeningSession(snapshot)
            case .readingSettings:
                return try await dispatchReadingSettings(snapshot)
            case .safetyBlock:
                return try await dispatchSafetyBlock(snapshot)
            case .safetyReport:
                return try await dispatchSafetyReport(snapshot)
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
            // route updates a note's content or tags. No request is built, so
            // nothing reaches the wire, and the row is held and counted (never
            // deleted, never reported applied) instead of being retried against
            // a route that can never accept it.
            return .quarantined(.unrepresentableOnDeployedContract)
        } else {
            if let settled = try await settledCreateOutcome(
                snapshot: snapshot,
                localAnnotationId: payload.localAnnotationId
            ) {
                return settled
            }
            // Create new entry. `POST /book/me/notebook` creates HIGHLIGHTS only
            // (notebook-highlights-core.ts:178-185 rejects any other `type` with
            // 400 unsupported_type) and requires an integer chapterNumber the
            // journal does not carry. `Endpoints.postNotebookEntry` refuses both
            // before transport; the row is then held for the backend create
            // route this needs. See the drift ledger, notebook.post.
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
                chapterNumber: storedChapterNumber(snapshot),
                type: payload.type,
                content: payload.content,
                snippet: payload.quote,
                color: payload.color,
                anchor: anchor
            )
            let endpoint: Endpoint
            do {
                endpoint = try Endpoints.postNotebookEntry(request)
            } catch is NotebookContractError {
                return .quarantined(.unrepresentableOnDeployedContract)
            }
            let response: NotebookCreateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
            // `highlightId` is the BARE id: the create response projects
            // `"highlight:<uuid>"` but DELETE/PATCH key on the raw stored id
            // (`notebook/route.ts:226,244-249`).
            try await recordConfirmedCreate(
                snapshot: snapshot,
                serverEntryId: response.highlightId,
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
            let endpoint: Endpoint
            do {
                endpoint = try Endpoints.patchNotebookEntry(entryId: entryId, body: body)
            } catch is NotebookContractError {
                // No applicable field for the deployed route to write. Held, not
                // sent — see the note-edit branch of dispatchNotebookWrite.
                return .quarantined(.unrepresentableOnDeployedContract)
            }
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
            // `chapterNumber` is the one deployed create field the native
            // annotation journal does not carry: `HighlightWritePayload` stores
            // the opaque string `chapterId` ("ch-ah-1"), which is not derivable
            // into the integer the route requires
            // (notebook-highlights-core.ts:156-161). `postNotebookEntry` throws
            // NotebookContractError.missingChapterNumber for such a body, so NO
            // request is built and none is sent: the row is quarantined —
            // held, counted, surfaced, never deleted — instead of burning three
            // dispatch attempts on a guaranteed 400. See the notebook.post entry
            // in the drift ledger for the routed fix.
            let request = NotebookEntryRequest(
                bookId: payload.bookId,
                chapterId: payload.chapterId,
                chapterNumber: storedChapterNumber(snapshot),
                type: NotebookEntryRequest.servableType,
                content: nil,
                snippet: payload.snippet,
                color: payload.color,
                anchor: anchor
            )
            let endpoint: Endpoint
            do {
                endpoint = try Endpoints.postNotebookEntry(request)
            } catch is NotebookContractError {
                return .quarantined(.unrepresentableOnDeployedContract)
            }
            let response: NotebookCreateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
            // `highlightId` is the BARE id: the create response projects
            // `"highlight:<uuid>"` but DELETE/PATCH key on the raw stored id
            // (`notebook/route.ts:226,244-249`).
            try await recordConfirmedCreate(
                snapshot: snapshot,
                serverEntryId: response.highlightId,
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
        // `DELETE /book/me/notebook?id=` is served by the deployed collection
        // route (`notebook/route.ts:239-253`), so the delete goes on the wire.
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

    /// Replays one measured LISTENING increment (WP-AUDIO-02).
    ///
    /// Rebuilds the audio wire body from the row rather than the reading one, so
    /// the increment keeps the `chapterNumber` and `source: "audio"` context it
    /// was measured with. The row's `occurredAt` travels with it: the deployed
    /// route buckets by reading DAY (`…/reading-sessions/route.ts:56-60`), so a
    /// commute banked offline is credited to the day it was listened to and not
    /// to whenever the drain happened to run.
    private func dispatchListeningSession(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: ListeningSessionPayload.self)
        // No measured increment: the deployed validator rejects the request
        // (400 invalid_input) and there is no truthful duration to substitute.
        // Hold the row rather than invent listening time or drop it as a
        // silent success.
        guard let deltaMs = payload.deltaMs else {
            return .quarantined(.missingRequiredField)
        }
        let endpoint: Endpoint
        do {
            endpoint = try Endpoints.postAudioSessionEvent(
                event: payload.event,
                bookId: payload.bookId,
                chapterNumber: payload.chapterNumber,
                sessionId: payload.sessionId,
                // The producer clamped this into the deployed 1…3_600_000 range
                // before the row was written; the body validates it again.
                listeningSeconds: Double(deltaMs) / 1000,
                occurredAt: payload.occurredAt
            )
        } catch is ReadingSessionContractError {
            // Outside the deployed range: unrepresentable, not transient.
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

    /// The integer chapter carried by the stored payload blob, if any.
    /// See ``StoredChapterNumber`` for why this is read off the JSON.
    private func storedChapterNumber(_ snapshot: SyncMutationSnapshot) -> Int? {
        (try? snapshot.decodePayload(as: StoredChapterNumber.self))?.chapterNumber
    }

    func decodeStoredPayload<Payload: Decodable>(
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

// MARK: - Request bodies (private to dispatch)

/// The `{ settings: {...} }` wire shape `PATCH /book/me/settings` reads.
///
/// Replays what the online repository sends, reconstructed here because the
/// dispatch layer must not depend on the SettingsFeature repository type. It is
/// declared at file scope rather than inside `dispatchReadingSettings` so the
/// native contract verifier can resolve the body type it pins for this call
/// site: a function-local struct hides the wire identity the gate exists to
/// prove.
private struct ReadingSettingsBody: Encodable, Sendable {
    struct Settings: Encodable, Sendable {
        let defaultDepth: String?
        let readingTone: String?
        let fontScale: Double?
        let audioSpeed: Double?
    }
    let settings: Settings
}

// MARK: - Response stubs (private to dispatch)

/// Minimal wrapper to satisfy `Decodable` for `PATCH /book/me/books/{bookId}/state`.
private struct BookStateResponseEnvelope: Decodable, Sendable {
    let state: WrappedState?
    struct WrappedState: Decodable, Sendable {
        let currentChapterId: String?
    }
}
