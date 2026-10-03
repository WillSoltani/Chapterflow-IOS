import Foundation
import SwiftData
import Persistence
import Models

// MARK: - SyncMutationSnapshot

/// A `Sendable` snapshot of a ``PendingMutation``, safe to pass across actor boundaries.
///
/// ``PendingMutation`` is a SwiftData `@Model` and is therefore not `Sendable`.
/// This value type captures the fields the SyncEngine needs so the actor can
/// read payload data without violating SwiftData isolation.
struct SyncMutationSnapshot: Sendable {
    let mutationId: String
    let userId: String
    let kindRaw: String
    let payloadJSON: String
    let attemptCount: Int

    init(from mutation: PendingMutation) {
        mutationId = mutation.mutationId
        userId = mutation.userId
        kindRaw = mutation.kindRaw
        payloadJSON = mutation.payloadJSON
        attemptCount = mutation.attemptCount
    }

    var kind: MutationKind? { MutationKind(rawValue: kindRaw) }

    /// Decodes the stored payload JSON into a `Decodable` type.
    func decodePayload<P: Decodable>(as type: P.Type) throws -> P {
        try JSONDecoder().decode(type, from: Data(payloadJSON.utf8))
    }
}

enum AnnotationCreateReconciliationState: Sendable, Equatable {
    case needsCreate
    case reconciled
}

private enum AnnotationReconciliationFailure: Error, Sendable {
    case missingLocalAnnotation
    case inconsistentLocalAnnotation
    case mutationIdentityCollision
    case missingServerEntryId
}

// MARK: - SyncStore

/// A dedicated `@ModelActor` for the SyncEngine's SwiftData operations.
///
/// All methods run on a private background context so they never block the main
/// actor. They return `Sendable` value types (snapshots, counts) that the
/// ``SyncEngine`` actor can consume without isolation violations.
@ModelActor
actor SyncStore {

    // MARK: - Fetch

    /// Returns all pending mutations for a user, ordered by creation time (FIFO).
    ///
    /// Mutations in `inflight` state (left over from a previous interrupted drain)
    /// are reset to `pending` so the engine replays them, and held annotation
    /// creates whose chapter now resolves are re-armed first
    /// (``rearmResolvableHeldAnnotations(userId:)``), so every drain — session
    /// start, reconnect, foreground — picks up a chapter cached since the last one.
    func fetchPendingMutations(userId: String) throws -> [SyncMutationSnapshot] {
        try rearmResolvableHeldAnnotations(userId: userId)
        // Reset any stuck inflight mutations from a previous crashed drain.
        let inflightDesc = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == userId && $0.statusRaw == "inflight" }
        )
        let inflight = try modelContext.fetch(inflightDesc)
        for mutation in inflight {
            mutation.statusRaw = MutationStatus.pending.rawValue
        }
        if !inflight.isEmpty {
            try modelContext.save()
        }

        let quarantinedStatus = MutationStatus.quarantined.rawValue
        var descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate {
                $0.userId == userId && $0.statusRaw != quarantinedStatus
            },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        descriptor.fetchLimit = 200
        let results = try modelContext.fetch(descriptor)
        return results.map { SyncMutationSnapshot(from: $0) }
    }

    /// Counts all retained mutations for a user (including failed and quarantined entries).
    func countPendingMutations(userId: String) throws -> Int {
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == userId }
        )
        return try modelContext.fetchCount(descriptor)
    }

    /// Counts the quarantined mutations for a user — the terminal, held rows that
    /// require operator recovery. Exposed so the UI/API can surface a non-zero
    /// count instead of letting terminal failures vanish silently.
    func countQuarantinedMutations(userId: String) throws -> Int {
        let quarantinedStatus = MutationStatus.quarantined.rawValue
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == userId && $0.statusRaw == quarantinedStatus }
        )
        return try modelContext.fetchCount(descriptor)
    }

    /// Counts this account's held or failed notebook-family rows (highlight and
    /// note/bookmark/capture/AI-note writes, deletes): work not in the account yet.
    func countNotebookFamilyUnsaved(userId: String) throws -> Int {
        let quarantined = MutationStatus.quarantined.rawValue
        let failed = MutationStatus.failed.rawValue
        let write = MutationKind.notebookWrite.rawValue
        let highlight = MutationKind.highlightWrite.rawValue
        let delete = MutationKind.notebookDelete.rawValue
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate {
                $0.userId == userId
                    && ($0.statusRaw == quarantined || $0.statusRaw == failed)
                    && ($0.kindRaw == write || $0.kindRaw == highlight || $0.kindRaw == delete)
            }
        )
        return try modelContext.fetchCount(descriptor)
    }

    // MARK: - Held annotation re-arm

    /// Releases reader creates a build held because they carried no chapter
    /// number, once the chapter resolves from this account's cache.
    ///
    /// Candidates: this account's `highlightWrite`/`notebookWrite` CREATE rows
    /// quarantined as `unrepresentable_on_deployed_contract` that name a chapter
    /// but carry no `chapterNumber` and are not book-level. A resolved number is
    /// written into the stored JSON and the row returns to `pending` with its
    /// `mutationId` (the server's `Idempotency-Key` replay still dedupes) and
    /// attempt count unchanged; the written number makes this happen exactly
    /// once. A row that does not resolve is left as it was — held and counted.
    @discardableResult
    func rearmResolvableHeldAnnotations(userId: String) throws -> Int {
        let quarantined = MutationStatus.quarantined.rawValue
        let reason = MutationQuarantineReason.unrepresentableOnDeployedContract.safeCode
        let write = MutationKind.notebookWrite.rawValue
        let highlight = MutationKind.highlightWrite.rawValue
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate {
                $0.userId == userId && $0.statusRaw == quarantined && $0.lastError == reason
                    && ($0.kindRaw == write || $0.kindRaw == highlight)
            }
        )
        var rearmed = 0
        var resolved: [[String]: Int?] = [:]   // one cache read per chapter per pass
        for row in try modelContext.fetch(descriptor) {
            guard var object = Self.heldChapterlessCreate(row),
                  let bookId = object["bookId"] as? String,
                  let chapterId = object["chapterId"] as? String else { continue }
            let number = try resolved[[bookId, chapterId]] ?? NotebookChapterNumberResolver.chapterNumber(
                userId: userId, bookId: bookId, chapterId: chapterId, in: modelContext
            )
            resolved[[bookId, chapterId]] = number
            guard let number else { continue }
            object["chapterNumber"] = number
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            guard let json = String(bytes: data, encoding: .utf8) else { continue }
            row.payloadJSON = json
            row.statusRaw = MutationStatus.pending.rawValue
            row.lastError = nil
            rearmed += 1
        }
        if rearmed > 0 { try saveOrRollback() }
        return rearmed
    }

    /// The stored JSON of a held reader create lacking only its chapter number;
    /// `nil` for an edit, a book-level note, a capture, a numbered or unreadable row.
    private static func heldChapterlessCreate(_ row: PendingMutation) -> [String: Any]? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(row.payloadJSON.utf8))) as? [String: Any],
              object["entryId"] == nil || object["entryId"] is NSNull,
              object["chapterNumber"] == nil || object["chapterNumber"] is NSNull,
              object["isBookLevel"] as? Bool != true else { return nil }
        if row.kind == .notebookWrite {
            guard let type = object["type"] as? String, ["note", "bookmark", "highlight"].contains(type) else {
                return nil
            }
        }
        return object
    }

    // MARK: - Status updates

    /// Marks a mutation as `inflight` so it isn't double-drained on rapid retriggers.
    func markInflight(mutationId: String) throws {
        guard let mutation = try fetchMutation(mutationId: mutationId) else { return }
        mutation.statusRaw = MutationStatus.inflight.rawValue
        try modelContext.save()
    }

    /// Records a failure using a closed, privacy-safe code, applying the terminal
    /// retry policy: once a row has failed `maxAttempts` times it is moved to
    /// `quarantined` (held, never deleted, exposed as a count) instead of being
    /// retried forever. Returns `true` when the row crossed into quarantine.
    ///
    /// - Parameter subjectId: the identity a later reader keys this work on
    ///   (``SyncMutationSnapshot/acknowledgementSubject``). Crossing into
    ///   quarantine is a SETTLED outcome and is recorded in the same save, so the
    ///   reader learns "rejected" rather than being left to guess from a row that
    ///   quietly left the drainable set.
    @discardableResult
    func markFailed(
        mutationId: String,
        failureCode: MutationFailureCode,
        subjectId: String? = nil,
        maxAttempts: Int = SyncStore.defaultTerminalRetryCeiling
    ) throws -> Bool {
        guard let mutation = try fetchMutation(mutationId: mutationId) else { return false }
        let nextAttempt = mutation.attemptCount + 1
        mutation.attemptCount = nextAttempt
        if nextAttempt >= maxAttempts {
            mutation.statusRaw = MutationStatus.quarantined.rawValue
            mutation.lastError = MutationQuarantineReason.terminalRetryExhausted.safeCode
            stageOutcome(.terminal, for: mutation, subjectId: subjectId)
            try modelContext.save()
            return true
        }
        mutation.statusRaw = MutationStatus.failed.rawValue
        mutation.lastError = failureCode.rawValue
        try modelContext.save()
        return false
    }

    /// The number of failed dispatch attempts after which a mutation is
    /// quarantined rather than retried again (terminal-error policy).
    static let defaultTerminalRetryCeiling = 8

    /// Retains an unsafe-to-dispatch mutation with a closed quarantine reason.
    func markQuarantined(
        mutationId: String,
        reason: MutationQuarantineReason,
        subjectId: String? = nil
    ) throws {
        guard let mutation = try fetchMutation(mutationId: mutationId) else { return }
        mutation.statusRaw = MutationStatus.quarantined.rawValue
        mutation.lastError = reason.safeCode
        stageOutcome(.quarantined, for: mutation, subjectId: subjectId)
        try modelContext.save()
    }

    /// Removes a synced (or idempotently accepted) mutation from the outbox, and
    /// records — in the same save — that the server is the reason it went.
    ///
    /// The record is the point. Deleting the row destroys the only local evidence
    /// that this work was ever owed, so without it a later reader can only infer
    /// what happened from the row's absence — and a quarantined row is absent from
    /// the drainable set too. One says "the server has it", the other says "the
    /// server refused it", and inference cannot tell them apart.
    @discardableResult
    func deleteMutation(
        mutationId: String,
        outcome: DispatchOutcomeClass = .applied,
        subjectId: String? = nil
    ) throws -> Bool {
        try Task.checkCancellation()
        guard let mutation = try fetchMutation(mutationId: mutationId) else { return false }
        try Task.checkCancellation()
        stageCreateReceiptRemoval(mutationId: mutationId, userId: mutation.userId)
        stageOutcome(outcome, for: mutation, subjectId: subjectId)
        modelContext.delete(mutation)
        try modelContext.save()
        return true
    }

    /// Stages the dispatcher's settled verdict for one row. No-op without a
    /// subject: see ``SyncMutationSnapshot/acknowledgementSubject``.
    private func stageOutcome(
        _ outcome: DispatchOutcomeClass,
        for mutation: PendingMutation,
        subjectId: String?
    ) {
        guard let subjectId, let kind = mutation.kind else { return }
        MutationOutcomeLedger.stage(
            outcome,
            mutationId: mutation.mutationId,
            for: MutationOutcomeSubject(
                userId: mutation.userId, kind: kind, subjectId: subjectId
            ),
            in: modelContext
        )
    }

    // MARK: - Post-sync state updates

    /// Checks local state before a reader-annotation create is transported.
    /// A prior server response may already have been reconciled before a crash
    /// left the journal row behind; that row can be removed without another POST.
    func annotationCreateReconciliationState(
        localAnnotationId: String
    ) throws -> AnnotationCreateReconciliationState {
        try Task.checkCancellation()
        guard let annotation = try fetchAnnotation(annotationId: localAnnotationId) else {
            throw AnnotationReconciliationFailure.missingLocalAnnotation
        }
        if let serverEntryId = annotation.serverEntryId, !serverEntryId.isEmpty {
            return .reconciled
        }
        guard annotation.syncStatus != .synced else {
            throw AnnotationReconciliationFailure.inconsistentLocalAnnotation
        }
        return .needsCreate
    }

    /// Stores the create response before the mutation may be reported applied.
    ///
    /// Two records are written in ONE save:
    ///
    /// 1. a ``createReceiptKey`` receipt against the journal row that carried the
    ///    create — the producer-agnostic proof that the server already answered;
    /// 2. for producers that own a local annotation row, that row's
    ///    `serverEntryId` link.
    ///
    /// The receipt is what protects producers with no local annotation row at all
    /// (`AskTheBookModel.saveToNotebook` caches a `CachedNotebookEntry`, not a
    /// `LocalAnnotation`). Without it their retained journal row looks like an
    /// un-sent create and the next drain POSTs the same answer a second time.
    ///
    /// If a delete was requested while create was inflight, the row remains a
    /// tombstone and the deterministic delete mutation is inserted in this save.
    func recordConfirmedNotebookCreate(
        mutationId: String,
        userId: String,
        serverEntryId: String,
        localAnnotationId: String?
    ) throws {
        try Task.checkCancellation()
        guard !serverEntryId.isEmpty else {
            throw AnnotationReconciliationFailure.missingServerEntryId
        }
        if let localAnnotationId {
            try stageAnnotationCreateReconciliation(
                localAnnotationId: localAnnotationId,
                serverEntryId: serverEntryId,
                userId: userId
            )
        }
        try Task.checkCancellation()
        stageCreateReceipt(mutationId: mutationId, userId: userId, serverEntryId: serverEntryId)
        if serverEntryId.hasPrefix("capture:") {
            // The capture screen's only evidence that the ACCOUNT holds this
            // capture. Recorded in the same save as the receipt, under the
            // account that sent it, in the ledger account erasure removes
            // (`AccountLocalStore.mutationOutcomeLedger`).
            MutationOutcomeLedger.stage(
                .applied,
                mutationId: mutationId,
                for: MutationOutcomeSubject(userId: userId, kind: .notebookWrite, subjectId: serverEntryId),
                in: modelContext
            )
        }
        try saveOrRollback()
    }

    /// Whether the server has already answered the create carried by this journal
    /// row. `true` means the entry EXISTS in the account and must not be POSTed
    /// again, whatever the producer.
    func hasConfirmedNotebookCreate(mutationId: String, userId: String) throws -> Bool {
        try Task.checkCancellation()
        guard let receipt = try fetchCreateReceipt(mutationId: mutationId, userId: userId) else {
            return false
        }
        return !receipt.value.isEmpty
    }

    /// Mutates (but does not save) the local annotation row the create belongs to.
    private func stageAnnotationCreateReconciliation(
        localAnnotationId: String,
        serverEntryId: String,
        userId: String
    ) throws {
        guard let annotation = try fetchAnnotation(annotationId: localAnnotationId) else {
            throw AnnotationReconciliationFailure.missingLocalAnnotation
        }
        if let existingServerID = annotation.serverEntryId,
           existingServerID != serverEntryId {
            throw AnnotationReconciliationFailure.inconsistentLocalAnnotation
        }

        var deleteMutation: PendingMutation?
        if annotation.syncStatus == .pendingDelete {
            let payload = NotebookDeletePayload(
                localAnnotationId: localAnnotationId,
                serverEntryId: serverEntryId
            )
            let mutationID = AnnotationMutationID.delete(localAnnotationId: localAnnotationId)
            if let existing = try fetchMutation(mutationId: mutationID) {
                guard existing.userId == userId,
                      existing.kind == .notebookDelete,
                      (try? existing.decodePayload(as: NotebookDeletePayload.self)) == payload else {
                    throw AnnotationReconciliationFailure.mutationIdentityCollision
                }
            } else {
                deleteMutation = try PendingMutation.make(
                    mutationId: mutationID,
                    userId: userId,
                    kind: .notebookDelete,
                    payload: payload
                )
            }
        }

        try Task.checkCancellation()
        annotation.serverEntryId = serverEntryId
        if annotation.syncStatus != .pendingDelete {
            annotation.syncStatus = .synced
        }
        if let deleteMutation {
            modelContext.insert(deleteMutation)
        }
    }

    /// Removes a hidden local tombstone only after DELETE has succeeded.
    func removeConfirmedAnnotationDelete(
        localAnnotationId: String,
        serverEntryId: String
    ) throws {
        try Task.checkCancellation()
        guard let annotation = try fetchAnnotation(annotationId: localAnnotationId) else {
            // A previous confirmed pass may have removed the row before a crash
            // left only the central mutation. The desired local state already holds.
            return
        }
        guard annotation.syncStatus == .pendingDelete,
              annotation.serverEntryId == serverEntryId else {
            throw AnnotationReconciliationFailure.inconsistentLocalAnnotation
        }
        try Task.checkCancellation()
        modelContext.delete(annotation)
        try saveOrRollback()
    }

    /// After a successful quiz submit, clears the `pendingGrading` flag so the
    /// QuizFeature repository knows the result is now available from the server.
    ///
    /// The CachedQuizState is reset to `.ready` rather than deleted so the UI
    /// can immediately offer the quiz again (the repo will pull fresh progress).
    func clearQuizPendingGrading(bookId: String, chapterNumber: Int, userId: String) throws {
        let rowId = CachedQuizState.makeRowId(
            userId: userId, bookId: bookId, chapterNumber: chapterNumber
        )
        let descriptor = FetchDescriptor<CachedQuizState>(
            predicate: #Predicate { $0.rowId == rowId }
        )
        guard let state = try modelContext.fetch(descriptor).first else { return }
        guard state.statusRaw == QuizCacheStatus.pendingGrading.rawValue else { return }
        state.statusRaw = QuizCacheStatus.ready.rawValue
        try modelContext.save()
    }

    // MARK: - Create receipts

    /// The durable key under which a confirmed notebook create is recorded.
    ///
    /// Scoped by account as well as by journal row so a receipt can never be read
    /// across an account boundary, and so an account's receipts are identifiable
    /// as that account's data.
    private static func createReceiptKey(mutationId: String, userId: String) -> String {
        "sync.notebook.create-receipt.\(userId).\(mutationId)"
    }

    private func fetchCreateReceipt(mutationId: String, userId: String) throws -> CachedKeyValue? {
        let key = Self.createReceiptKey(mutationId: mutationId, userId: userId)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    /// Writes (but does not save) the receipt for a confirmed create.
    private func stageCreateReceipt(mutationId: String, userId: String, serverEntryId: String) {
        let key = Self.createReceiptKey(mutationId: mutationId, userId: userId)
        if let existing = try? fetchCreateReceipt(mutationId: mutationId, userId: userId) {
            existing.value = serverEntryId
            existing.updatedAt = Date()
            return
        }
        modelContext.insert(CachedKeyValue(key: key, value: serverEntryId))
    }

    /// Drops the receipt for a journal row that is being removed. Called in the
    /// same save as the row's deletion, so the pair can never disagree: while the
    /// row exists its receipt exists, and once the row is gone nothing can replay
    /// it anyway.
    private func stageCreateReceiptRemoval(mutationId: String, userId: String) {
        guard let receipt = try? fetchCreateReceipt(mutationId: mutationId, userId: userId) else {
            return
        }
        modelContext.delete(receipt)
    }

    // MARK: - Private

    private func fetchMutation(mutationId: String) throws -> PendingMutation? {
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.mutationId == mutationId }
        )
        return try modelContext.fetch(descriptor).first
    }

    private func fetchAnnotation(annotationId: String) throws -> LocalAnnotation? {
        let descriptor = FetchDescriptor<LocalAnnotation>(
            predicate: #Predicate { $0.annotationId == annotationId }
        )
        return try modelContext.fetch(descriptor).first
    }

    private func saveOrRollback() throws {
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }
}

// MARK: - Chapter number resolver

/// Resolves a reader annotation's integer chapter number from the account's
/// OWN cache — never by parsing the opaque `chapterId` string. Sources, in order:
/// 1. `CachedChapter` rows of (`userId`, `bookId`), which `LiveReaderRepository`
///    writes when a chapter is read: the row's `number` column, for the row whose
///    `dataJSON` (an encoded `Chapter`) names this `chapterId`;
/// 2. the `CachedManifest` of (`userId`, `bookId`), written by the download path:
///    `chapters[].chapterId → number`.
///
/// `nil` when neither names the chapter or the cache disagrees with itself (two
/// numbers for one id): unknown, never guessed. Public so the reader producer
/// (ReaderFeature depends on this package) journals it in its annotation's save.
public enum NotebookChapterNumberResolver {

    public static func chapterNumber(
        userId: String,
        bookId: String,
        chapterId: String,
        in context: ModelContext
    ) throws -> Int? {
        guard !userId.isEmpty, !bookId.isEmpty, !chapterId.isEmpty else { return nil }
        // The id as the encoder writes it (escapes included), to skip decoding
        // chapter blobs that cannot name it; a match is still confirmed by decode.
        guard let needle = String(bytes: try JSONEncoder().encode(chapterId), encoding: .utf8) else { return nil }
        let chapters = try context.fetch(FetchDescriptor<CachedChapter>(
            predicate: #Predicate { $0.userId == userId && $0.bookId == bookId }
        ))
        let fromChapters = Set(chapters.compactMap { row -> Int? in
            guard row.dataJSON.contains(needle),
                  let probe = try? JSONDecoder().decode(ChapterIdentityProbe.self, from: Data(row.dataJSON.utf8)),
                  probe.identity == chapterId else { return nil }
            return row.number
        })
        if !fromChapters.isEmpty { return fromChapters.count == 1 ? fromChapters.first : nil }

        let rowId = CachedManifest.makeRowId(userId: userId, bookId: bookId)
        var manifestDescriptor = FetchDescriptor<CachedManifest>(predicate: #Predicate { $0.rowId == rowId })
        manifestDescriptor.fetchLimit = 1
        guard let manifest = try context.fetch(manifestDescriptor).first,
              manifest.userId == userId,
              let probe = try? JSONDecoder().decode(ManifestChaptersProbe.self, from: Data(manifest.dataJSON.utf8))
        else { return nil }
        let fromManifest = Set(probe.chapters.compactMap { $0.identity == chapterId ? $0.number : nil })
        return fromManifest.count == 1 ? fromManifest.first : nil
    }

    private struct ChapterIdentityProbe: Decodable {
        let chapterId: String?, id: String?, number: Int?
        var identity: String? { chapterId ?? id }
    }

    private struct ManifestChaptersProbe: Decodable {
        let chapters: [ChapterIdentityProbe]

        private enum CodingKeys: String, CodingKey { case chapters }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // One malformed chapter entry must not hide the others.
            chapters = (try c.decode([Lossy].self, forKey: .chapters)).compactMap(\.value)
        }

        private struct Lossy: Decodable {
            let value: ChapterIdentityProbe?
            init(from decoder: any Decoder) throws { value = try? ChapterIdentityProbe(from: decoder) }
        }
    }
}
