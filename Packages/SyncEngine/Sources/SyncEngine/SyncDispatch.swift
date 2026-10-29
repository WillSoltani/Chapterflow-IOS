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

enum MutationQuarantineReason: String, Sendable, Equatable, CaseIterable {
    case unknownKind = "unknown_kind"
    case malformedPayload = "malformed_payload"
    case missingRequiredField = "missing_required_field"
    case ambiguousLocalDuplicate = "ambiguous_local_duplicate"
    case unsupportedPayloadVersion = "unsupported_payload_version"
    /// A dispatch failed repeatedly up to the terminal retry ceiling. The row is
    /// held (never deleted) and exposed as a quarantine count so it stops being
    /// retried forever — the terminal-error policy required by AGENTS §13.
    case terminalRetryExhausted = "terminal_retry_exhausted"
    /// The stored value cannot be expressed on the contract at all — a reader
    /// create whose integer `chapterNumber` is not known yet (re-armed by
    /// ``SyncStore`` once the chapter resolves), an edit the addressed entry
    /// cannot take, or a reading increment outside the accepted 1…3_600_000 ms
    /// range. Retrying as-is cannot succeed, so nothing is sent and the row is
    /// held and surfaced, never deleted.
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

/// A view of a `.notebookWrite` blob that reads ONLY its `type`, so a capture
/// upload (``NotebookCaptureWritePayload``) is told apart from a note or
/// bookmark before either typed payload is decoded.
private struct StoredEntryType: Decodable, Sendable {
    let type: String?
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
        if (try? snapshot.decodePayload(as: StoredEntryType.self))?.type == "capture" {
            return try await dispatchCaptureCreate(snapshot)
        }
        let payload = try decodeStoredPayload(snapshot, as: NotebookWritePayload.self)
        if let entryId = payload.entryId {
            // A note text edit. The W1 PATCH applies `content` / `tags` to a
            // first-class `note:<uuid>`; any other id (a highlight, a derived
            // note, a bookmark) cannot take it, so `patchNotebookEntry` refuses
            // and the row is held rather than spent on a certain 4xx.
            let endpoint: Endpoint
            do {
                endpoint = try Endpoints.patchNotebookEntry(
                    entryId: entryId,
                    body: NotebookUpdateRequest(content: payload.content, tags: payload.tags)
                )
            } catch is NotebookContractError {
                return .quarantined(.unrepresentableOnDeployedContract)
            }
            let _: NotebookUpdateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
            return .applied
        }
        if let settled = try await settledCreateOutcome(
            snapshot: snapshot,
            localAnnotationId: payload.localAnnotationId
        ) {
            return settled
        }
        // A W1 first-class create (or a highlight carried on this kind). A reader
        // row with no chapterNumber is refused by `postNotebookEntry` and held;
        // only an explicitly book-level note goes out with `chapterNumber: null`.
        let request = NotebookEntryRequest(
            bookId: payload.bookId,
            chapterId: payload.chapterId,
            chapterNumber: payload.chapterNumber,
            type: payload.type,
            content: payload.content,
            snippet: payload.quote,
            color: payload.color,
            anchor: payload.anchor.map(Self.wireAnchor),
            tags: payload.tags,
            isBookLevel: payload.isBookLevel == true
        )
        return try await sendCreate(request, snapshot: snapshot, localAnnotationId: payload.localAnnotationId)
    }

    /// Uploads one imported Share/Action capture (client half of CL-100). A 201
    /// or a 200 (already held, first write wins) both confirm it.
    private func dispatchCaptureCreate(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: NotebookCaptureWritePayload.self)
        if let settled = try await settledCreateOutcome(snapshot: snapshot, localAnnotationId: nil) {
            return settled
        }
        let request = NotebookEntryRequest.capture(.init(
            captureId: payload.captureId,
            kind: payload.kind,
            content: payload.content,
            userNote: payload.userNote,
            sourceTitle: payload.sourceTitle,
            sourceURL: payload.sourceURL,
            capturedAt: payload.capturedAt
        ))
        return try await sendCreate(request, snapshot: snapshot, localAnnotationId: nil)
    }

    /// Sends one notebook create and records the server's id before reporting
    /// it applied. A body the route must reject is held, never sent.
    private func sendCreate(
        _ request: NotebookEntryRequest,
        snapshot: SyncMutationSnapshot,
        localAnnotationId: String?,
        sentHighlight: HighlightWritePayload? = nil
    ) async throws -> MutationDispatchOutcome {
        let endpoint: Endpoint
        do {
            endpoint = try Endpoints.postNotebookEntry(request)
        } catch is NotebookContractError {
            return .quarantined(.unrepresentableOnDeployedContract)
        }
        let response: NotebookCreateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        // A highlight is stored by its BARE id (DELETE/PATCH key on the raw
        // highlight id); a first-class `note:`/`bookmark:`/`capture:` id verbatim.
        try await recordConfirmedCreate(
            snapshot: snapshot,
            serverEntryId: response.storedEntryId,
            localAnnotationId: localAnnotationId,
            sentHighlight: sentHighlight
        )
        return .applied
    }

    private static func wireAnchor(_ anchor: NotebookAnchorPayload) -> NotebookEntryRequest.Anchor {
        NotebookEntryRequest.Anchor(
            variantKey: anchor.variantKey,
            toneKey: anchor.toneKey,
            blockIndex: anchor.blockIndex,
            blockType: anchor.blockType,
            startChar: anchor.startChar,
            endChar: anchor.endChar,
            snippet: anchor.snippet
        )
    }

    private func dispatchHighlightWrite(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: HighlightWritePayload.self)
        let anchor = NotebookEntryRequest.Anchor(
            variantKey: payload.variantKey,
            toneKey: payload.toneKey,
            blockIndex: payload.blockIndex,
            blockType: payload.blockType,
            startChar: payload.startChar,
            endChar: payload.endChar,
            snippet: payload.snippet
        )
        if let entryId = payload.entryId {
            // The deployed PATCH applies color / snippet / anchor keyed by a
            // body `highlightId`.
            let body = NotebookUpdateRequest(color: payload.color, snippet: payload.snippet, anchor: anchor)
            let endpoint: Endpoint
            do {
                endpoint = try Endpoints.patchNotebookEntry(entryId: entryId, body: body)
            } catch is NotebookContractError {
                return .quarantined(.unrepresentableOnDeployedContract)
            }
            let _: NotebookUpdateResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
            return .applied
        }
        if let settled = try await settledCreateOutcome(
            snapshot: snapshot,
            localAnnotationId: payload.localAnnotationId
        ) {
            return settled
        }
        // The route requires an integer chapterNumber
        // (notebook-highlights-core.ts:156-161). A row without one — every row a
        // base build wrote — is refused before transport and held; SyncStore
        // re-arms it with the resolved number once its chapter is cached.
        let request = NotebookEntryRequest(
            bookId: payload.bookId,
            chapterId: payload.chapterId,
            chapterNumber: payload.chapterNumber,
            type: NotebookEntryRequest.servableType,
            snippet: payload.snippet,
            color: payload.color,
            anchor: anchor
        )
        // The payload as SENT: if the reader recoloured the highlight while this
        // create was on the wire, reconciliation journals one PATCH to the colour
        // the reader now sees (CL-015).
        return try await sendCreate(
            request, snapshot: snapshot, localAnnotationId: payload.localAnnotationId, sentHighlight: payload
        )
    }

    private func dispatchNotebookDelete(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: NotebookDeletePayload.self)
        guard payload.localAnnotationId?.isEmpty != true, !payload.serverEntryId.isEmpty else {
            return .quarantined(.missingRequiredField)
        }
        // `DELETE /book/me/notebook?id=`: a highlight by its bare id, a
        // first-class entry verbatim (`deleteNotebookEntry`).
        let endpoint = Endpoints.deleteNotebookEntry(entryId: payload.serverEntryId)
        let _: NotebookDeleteResponse = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        try Task.checkCancellation()
        if let localAnnotationId = payload.localAnnotationId {
            try await store.removeConfirmedAnnotationDelete(
                localAnnotationId: localAnnotationId,
                serverEntryId: payload.serverEntryId
            )
        }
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
        localAnnotationId: String?,
        sentHighlight: HighlightWritePayload?
    ) async throws {
        let store = self.store
        let mutationId = snapshot.mutationId
        let userId = snapshot.userId
        try await Task {
            try await store.recordConfirmedNotebookCreate(
                mutationId: mutationId,
                userId: userId,
                serverEntryId: serverEntryId,
                localAnnotationId: localAnnotationId,
                sentHighlight: sentHighlight
            )
        }.value
    }

    // MARK: - Stored-payload decoding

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
