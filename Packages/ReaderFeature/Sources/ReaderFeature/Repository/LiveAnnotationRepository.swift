import CoreKit
import Foundation
import Networking
import os
import Persistence
import SwiftData

/// Main-actor reader annotation store backed by the central mutation journal.
///
/// Local rows and their deterministic mutations share one SwiftData save. This
/// repository performs no transport and owns no retry loop; SyncEngine is the
/// sole dispatcher after `triggerSync` is called post-commit.
@MainActor
public final class LiveAnnotationRepository: AnnotationRepository {
    private let container: ModelContainer
    private var context: ModelContext
    private let accountID: String
    private let triggerSync: @Sendable () async -> Void
    private let workPermit: SessionWorkPermit
    private let chapterResolver: AnnotationChapterResolver
    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "AnnotationRepo")
    private var didInspectLegacyUploads = false

    public init(
        container: ModelContainer,
        accountID: String,
        triggerSync: @escaping @Sendable () async -> Void,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) {
        self.container = container
        self.context = ModelContext(container)
        self.accountID = accountID
        self.triggerSync = triggerSync
        self.workPermit = workPermit
        self.chapterResolver = AnnotationChapterResolver(accountID: accountID)
    }

    public func loadAnnotations(bookId: String, chapterId: String) async throws -> [LocalAnnotation] {
        try await prepareForOperation()
        let pendingDelete = LocalAnnotationSyncState.pendingDelete.rawValue
        let descriptor = FetchDescriptor<LocalAnnotation>(
            predicate: #Predicate {
                $0.bookId == bookId
                    && $0.chapterId == chapterId
                    && $0.syncState != pendingDelete
            },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        return try context.fetch(descriptor)
    }

    public func addHighlight(
        bookId: String,
        chapterId: String,
        anchor: AnnotationAnchor,
        color: HighlightColor
    ) async throws -> LocalAnnotation {
        try await prepareForOperation()
        let ticket = try workPermit.begin()
        let annotation = LocalAnnotation(
            bookId: bookId,
            chapterId: chapterId,
            type: "highlight",
            anchorJSON: anchor.asJSON(),
            colorRaw: color.rawValue,
            snippet: anchor.snippet,
            syncState: LocalAnnotationSyncState.pending.rawValue
        )
        let payload = HighlightWritePayload(
            localAnnotationId: annotation.annotationId,
            bookId: bookId,
            chapterId: chapterId,
            variantKey: anchor.variantKey,
            toneKey: anchor.toneKey,
            blockIndex: anchor.blockIndex,
            blockType: anchor.blockType,
            startChar: anchor.startChar,
            endChar: anchor.endChar,
            snippet: anchor.snippet,
            color: color.rawValue,
            chapterNumber: chapterNumber(bookId: bookId, chapterId: chapterId)
        )
        try persistCreate(annotation, payload: .highlight(payload), ticket: ticket)
        await triggerSync()
        return annotation
    }

    public func addNote(
        bookId: String,
        chapterId: String,
        anchor: AnnotationAnchor?,
        content: String
    ) async throws -> LocalAnnotation {
        try await prepareForOperation()
        let ticket = try workPermit.begin()
        let annotation = LocalAnnotation(
            bookId: bookId,
            chapterId: chapterId,
            type: "note",
            anchorJSON: anchor?.asJSON(),
            content: content,
            snippet: anchor?.snippet,
            syncState: LocalAnnotationSyncState.pending.rawValue
        )
        let payload = NotebookWritePayload(
            localAnnotationId: annotation.annotationId,
            bookId: bookId,
            chapterId: chapterId,
            type: "note",
            content: content,
            quote: anchor?.snippet,
            anchor: anchor.map(NotebookAnchorPayload.init),
            chapterNumber: chapterNumber(bookId: bookId, chapterId: chapterId)
        )
        try persistCreate(annotation, payload: .notebook(payload), ticket: ticket)
        await triggerSync()
        return annotation
    }

    public func toggleBookmark(bookId: String, chapterId: String) async throws -> LocalAnnotation? {
        try await prepareForOperation()
        let ticket = try workPermit.begin()
        let pendingDelete = LocalAnnotationSyncState.pendingDelete.rawValue
        let descriptor = FetchDescriptor<LocalAnnotation>(
            predicate: #Predicate {
                $0.type == "bookmark"
                    && $0.bookId == bookId
                    && $0.chapterId == chapterId
                    && $0.syncState != pendingDelete
            }
        )
        if let existing = try context.fetch(descriptor).first {
            if try stageDelete(existing, ticket: ticket) {
                await triggerSync()
            }
            return nil
        }

        let annotation = LocalAnnotation(
            bookId: bookId,
            chapterId: chapterId,
            type: "bookmark",
            syncState: LocalAnnotationSyncState.pending.rawValue
        )
        let payload = NotebookWritePayload(
            localAnnotationId: annotation.annotationId,
            bookId: bookId,
            chapterId: chapterId,
            type: "bookmark",
            chapterNumber: chapterNumber(bookId: bookId, chapterId: chapterId)
        )
        try persistCreate(annotation, payload: .notebook(payload), ticket: ticket)
        await triggerSync()
        return annotation
    }

    public func deleteAnnotation(_ annotation: LocalAnnotation) async throws {
        try await prepareForOperation()
        let ticket = try workPermit.begin()
        if try stageDelete(refreshed(annotation), ticket: ticket) {
            await triggerSync()
        }
    }

    /// Changes the colour of this ONE highlight row (CL-015); never a second
    /// create. The same three cases as ``stageDelete(_:ticket:)``:
    /// - confirmed (server id known): one `PATCH` keyed by that id is journaled;
    /// - create never sent: the pending create is rewritten to carry the colour;
    /// - create on the wire: only the row changes, and SyncEngine journals one
    ///   `PATCH` behind the create when the server's id arrives (it compares the
    ///   colour it SENT with the row's).
    /// The row's colour and its journal change in one save.
    public func recolourHighlight(_ highlight: LocalAnnotation, to color: HighlightColor) async throws {
        try await prepareForOperation()
        let ticket = try workPermit.begin()
        let annotation = try refreshed(highlight)
        guard annotation.type == "highlight", !annotation.isPendingDeletion else {
            throw AnnotationJournalFailure.notARecolourableHighlight
        }
        guard annotation.colorRaw != color.rawValue else { return }
        let createID = AnnotationMutationID.create(localAnnotationId: annotation.annotationId)
        let create = try fetchMutation(mutationID: createID)
        let createPayload = try create.map { try $0.decodePayload(as: HighlightWritePayload.self) }

        var update: PendingMutation?
        var rewrittenCreate: String?
        if let serverEntryID = annotation.serverEntryId {
            guard let base = createPayload ?? annotation.highlightPayload() else {
                throw AnnotationJournalFailure.notARecolourableHighlight
            }
            update = try PendingMutation.make(
                mutationId: AnnotationMutationID.update(localAnnotationId: annotation.annotationId),
                userId: accountID,
                kind: .highlightWrite,
                payload: base.recoloured(color.rawValue, entryId: serverEntryID)
            )
        } else if let create, let createPayload, create.attemptCount == 0,
                  create.status != .inflight, create.status != .failed {
            let data = try JSONEncoder().encode(createPayload.recoloured(color.rawValue, entryId: nil))
            rewrittenCreate = String(bytes: data, encoding: .utf8)
        } else if create == nil {
            throw AnnotationJournalFailure.missingServerEntryID
        }

        try commitContext(ticket: ticket) {
            annotation.colorRaw = color.rawValue
            if let rewrittenCreate, let create { create.payloadJSON = rewrittenCreate }
            if let update { context.insert(update) }
        }
        if update != nil { await triggerSync() }
    }

    /// The row as the store holds it NOW. A row the reader is holding was read
    /// before SyncEngine (another context) recorded its server id: deciding on
    /// that copy would treat a confirmed create as never sent — a recolour or
    /// delete that never reaches the server. Re-fetching refreshes it.
    private func refreshed(_ annotation: LocalAnnotation) throws -> LocalAnnotation {
        try fetchAnnotation(annotationID: annotation.annotationId) ?? annotation
    }

    /// The highlight's chapter number from this account's cache, read with the
    /// context the create is committed through; `nil` holds the create.
    private func chapterNumber(bookId: String, chapterId: String) -> Int? {
        chapterResolver.chapterNumber(bookId: bookId, chapterId: chapterId, in: context)
    }

    private func persistCreate(
        _ annotation: LocalAnnotation,
        payload: AnnotationCreatePayload,
        ticket: UInt64
    ) throws {
        let mutationID = AnnotationMutationID.create(localAnnotationId: annotation.annotationId)
        guard try fetchMutation(mutationID: mutationID) == nil else {
            throw AnnotationJournalFailure.mutationIdentityCollision
        }
        let mutation = try payload.makeMutation(
            mutationID: mutationID,
            accountID: accountID
        )
        try commitContext(ticket: ticket) {
            context.insert(annotation)
            context.insert(mutation)
        }
    }

    /// Returns true when central work remains and a drain should be signalled.
    private func stageDelete(_ annotation: LocalAnnotation, ticket: UInt64) throws -> Bool {
        if let serverEntryID = annotation.serverEntryId {
            return try stageServerDelete(
                annotation,
                serverEntryID: serverEntryID,
                ticket: ticket
            )
        }
        guard annotation.syncStatus != .synced else {
            throw AnnotationJournalFailure.missingServerEntryID
        }

        let createID = AnnotationMutationID.create(localAnnotationId: annotation.annotationId)
        let createMutation = try fetchMutation(mutationID: createID)
        let wasNeverSent = createMutation.map {
            $0.attemptCount == 0 && $0.status != .inflight && $0.status != .failed
        } ?? true

        if wasNeverSent {
            try commitContext(ticket: ticket) {
                if let createMutation {
                    context.delete(createMutation)
                }
                context.delete(annotation)
            }
            return false
        }

        // An inflight/previously attempted create is not an unsent local write.
        // Hide it now; reconciliation will add the delete once the server ID arrives.
        try commitContext(ticket: ticket) {
            annotation.syncStatus = .pendingDelete
        }
        return true
    }

    private func stageServerDelete(
        _ annotation: LocalAnnotation,
        serverEntryID: String,
        ticket: UInt64
    ) throws -> Bool {
        let payload = NotebookDeletePayload(
            localAnnotationId: annotation.annotationId,
            serverEntryId: serverEntryID
        )
        let mutationID = AnnotationMutationID.delete(localAnnotationId: annotation.annotationId)
        let existing = try fetchMutation(mutationID: mutationID)
        guard existing.map({ existingDeleteMatches($0, payload: payload) }) ?? true else {
            throw AnnotationJournalFailure.mutationIdentityCollision
        }
        let mutation = try existing == nil
            ? PendingMutation.make(
                mutationId: mutationID,
                userId: accountID,
                kind: .notebookDelete,
                payload: payload
            )
            : nil

        try commitContext(ticket: ticket) {
            annotation.syncStatus = .pendingDelete
            if let mutation {
                context.insert(mutation)
            }
        }
        return true
    }

    private func existingDeleteMatches(
        _ mutation: PendingMutation,
        payload: NotebookDeletePayload
    ) -> Bool {
        guard mutation.userId == accountID, mutation.kind == .notebookDelete else { return false }
        return (try? mutation.decodePayload(as: NotebookDeletePayload.self)) == payload
    }

    private func prepareForOperation() async throws {
        if try migrateLegacyUploadsIfNeeded() {
            await triggerSync()
        }
    }

    private func migrateLegacyUploadsIfNeeded() throws -> Bool {
        guard !didInspectLegacyUploads else { return false }
        let ticket = try workPermit.begin()
        let uploads = try context.fetch(FetchDescriptor<PendingAnnotationUpload>())
        guard !uploads.isEmpty else {
            didInspectLegacyUploads = true
            return false
        }

        let groups = Dictionary(grouping: uploads, by: \.annotationId)
        var diagnostics = LegacyMigrationDiagnostics()
        var actions: [LegacyMigrationAction] = []
        for upload in uploads {
            guard groups[upload.annotationId]?.count == 1 else {
                diagnostics.ambiguous += 1
                continue
            }
            guard let request = try? JSONDecoder().decode(
                LegacyAnnotationUploadRequest.self,
                from: Data(upload.requestJSON.utf8)
            ) else {
                diagnostics.malformed += 1
                continue
            }
            guard let annotation = try fetchAnnotation(annotationID: upload.annotationId) else {
                diagnostics.missingLocal += 1
                continue
            }
            guard request.matches(annotation),
                  let payload = AnnotationCreatePayload(request: request, annotation: annotation) else {
                diagnostics.ambiguous += 1
                continue
            }
            do {
                let action = try migrationAction(
                    upload: upload,
                    payload: payload,
                    localAnnotationID: annotation.annotationId
                )
                actions.append(action)
            } catch {
                diagnostics.ambiguous += 1
            }
        }

        if !actions.isEmpty {
            try commitContext(ticket: ticket) {
                for action in actions {
                    if let mutation = action.mutation {
                        context.insert(mutation)
                    }
                    context.delete(action.upload)
                }
            }
        }
        didInspectLegacyUploads = true
        logLegacyDiagnostics(diagnostics)
        return !actions.isEmpty
    }

    private func migrationAction(
        upload: PendingAnnotationUpload,
        payload: AnnotationCreatePayload,
        localAnnotationID: String
    ) throws -> LegacyMigrationAction {
        let mutationID = AnnotationMutationID.create(localAnnotationId: localAnnotationID)
        if let existing = try fetchMutation(mutationID: mutationID) {
            guard payload.matches(existing, accountID: accountID) else {
                throw AnnotationJournalFailure.mutationIdentityCollision
            }
            return LegacyMigrationAction(upload: upload, mutation: nil)
        }
        let mutation = try payload.makeMutation(mutationID: mutationID, accountID: accountID)
        mutation.attemptCount = upload.retryCount
        if upload.retryCount > 0 {
            mutation.statusRaw = MutationStatus.failed.rawValue
        }
        return LegacyMigrationAction(upload: upload, mutation: mutation)
    }

    private func logLegacyDiagnostics(_ diagnostics: LegacyMigrationDiagnostics) {
        if diagnostics.malformed > 0 {
            logger.warning(
                "Legacy annotation rows retained: code=malformed count=\(diagnostics.malformed)"
            )
        }
        if diagnostics.missingLocal > 0 {
            logger.warning(
                "Legacy annotation rows retained: code=missing_local count=\(diagnostics.missingLocal)"
            )
        }
        if diagnostics.ambiguous > 0 {
            logger.warning(
                "Legacy annotation rows retained: code=ambiguous count=\(diagnostics.ambiguous)"
            )
        }
    }

    private func fetchMutation(mutationID: String) throws -> PendingMutation? {
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.mutationId == mutationID }
        )
        return try context.fetch(descriptor).first
    }

    private func fetchAnnotation(annotationID: String) throws -> LocalAnnotation? {
        let descriptor = FetchDescriptor<LocalAnnotation>(
            predicate: #Predicate { $0.annotationId == annotationID }
        )
        return try context.fetch(descriptor).first
    }

    private func commitContext(ticket: UInt64, _ mutation: () throws -> Void) throws {
        try workPermit.commit(ticket) {
            do {
                try context.transaction {
                    try mutation()
                    try context.save()
                }
            } catch {
                context.rollback()
                context = ModelContext(container)
                throw error
            }
        }
    }
}

private enum AnnotationJournalFailure: Error {
    case missingServerEntryID
    case mutationIdentityCollision
    case notARecolourableHighlight
}

private struct LegacyMigrationDiagnostics {
    var malformed = 0
    var missingLocal = 0
    var ambiguous = 0
}

private struct LegacyMigrationAction {
    let upload: PendingAnnotationUpload
    let mutation: PendingMutation?
}

extension LegacyAnnotationUploadRequest {
    func matches(_ annotation: LocalAnnotation) -> Bool {
        guard bookId == annotation.bookId,
              chapterId == annotation.chapterId,
              type == annotation.type else { return false }
        switch type {
        case "highlight":
            return quote == annotation.snippet && color == annotation.colorRaw
        case "note":
            return content == annotation.content && quote == annotation.snippet
        case "bookmark":
            return content == nil
        default:
            return false
        }
    }
}

// MARK: - Legacy stored upload shape

/// The annotation-create request as `PendingAnnotationUpload.requestJSON` stored
/// it before the central mutation journal existed.
///
/// This is a PERSISTENCE artifact, not the current wire contract: the deployed
/// create route takes `chapterNumber` + a top-level `snippet` and a
/// `variant`/`tone` anchor (see `NotebookEntryRequest` in Networking). Decoding
/// legacy rows with the live wire type is what allowed the two to be conflated,
/// so the stored shape is modelled separately and read-only — existing rows must
/// still migrate intact.
struct LegacyAnnotationUploadRequest: Codable, Sendable {
    struct Anchor: Codable, Sendable {
        let variantKey: String
        let toneKey: String
        let blockIndex: Int
        let blockType: String
        let startChar: Int
        let endChar: Int
        let snippet: String
    }

    let bookId: String
    let chapterId: String
    let type: String
    let content: String?
    let quote: String?
    let color: String?
    let anchor: Anchor?

    init(
        bookId: String,
        chapterId: String,
        type: String,
        content: String? = nil,
        quote: String? = nil,
        color: String? = nil,
        anchor: Anchor? = nil
    ) {
        self.bookId = bookId
        self.chapterId = chapterId
        self.type = type
        self.content = content
        self.quote = quote
        self.color = color
        self.anchor = anchor
    }
}
