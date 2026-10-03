import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData

// MARK: - Mutation errors

/// A notebook write the app deliberately did **not** attempt.
///
/// The W1 collection route (`notebook/route.ts`, BACKEND e37a8b2) applies a
/// PATCH of `content`/`tags` to a first-class `note:<uuid>` only and a DELETE to
/// a highlight or a first-class `note:`/`bookmark:`/`capture:` id. A derived
/// entry (`note:<book>:<n>`, `bookmark:<book>:<n>:<i>`, `commitment:*`) has no
/// server-side representation for either, so such a write is refused before
/// transport rather than sent to produce a certain 4xx. The detail sheet never
/// offers it (``NotebookEntryCapability``).
public enum NotebookMutationError: Error, Equatable, LocalizedError {
    /// The contract cannot express this mutation, so the request was never sent.
    /// The user's text is retained on device as a held journal row; nothing was
    /// discarded and nothing was saved.
    case unsupportedByDeployedAPI

    public var errorDescription: String? {
        switch self {
        case .unsupportedByDeployedAPI:
            return "This change can't be saved to your account yet. It's kept on this device."
        }
    }
}

// MARK: - Hand-off to the one dispatcher

/// How the notebook hands its journaled writes to `SyncEngine`, the only
/// dispatcher of `PendingMutation`, and reads back what the engine knows.
///
/// EngagementFeature does not depend on SyncEngine, so the session composition
/// binds each closure to the engine and to the repository's own account (the
/// `ReviewsRepository` `dispatchGrades: syncEngine.drainPendingWork` pattern).
/// Nothing in this package POSTs a journaled row.
public struct NotebookOutboxDispatcher: Sendable {
    /// `SyncEngine.drainPendingWork(userId:)`: one pass that carries every row
    /// journaled before the call.
    public let drain: @Sendable () async -> Void
    /// `SyncEngine.retryNotebookWrites(userId:)`: Try Again.
    public let retry: @Sendable () async -> Void
    /// `SyncEngine.notebookUnsavedWriteCount(userId:)`: the one banner count.
    /// Throws when the journal is unreadable: unknown, never zero.
    public let unsavedCount: @Sendable () async throws -> Int
    /// `SyncEngine.notebookRetryableWriteCount(userId:)`.
    public let retryableCount: @Sendable () async throws -> Int

    public init(
        drain: @escaping @Sendable () async -> Void,
        retry: @escaping @Sendable () async -> Void,
        unsavedCount: @escaping @Sendable () async throws -> Int,
        retryableCount: @escaping @Sendable () async throws -> Int
    ) {
        self.drain = drain
        self.retry = retry
        self.unsavedCount = unsavedCount
        self.retryableCount = retryableCount
    }
}

/// The unsaved-writes measurement the Notebook banner may publish.
public struct NotebookUnsavedWrites: Sendable, Equatable {
    /// This account's quarantined plus failed notebook-family rows. `nil` is
    /// UNKNOWN (the journal, or a legacy queue, could not be read), never zero.
    public let unsaved: Int?
    /// The rows Try Again could land. Try Again is offered only when > 0.
    public let retryable: Int
}

/// What a write's journal row says after the hand-off.
public enum NotebookWriteOutcome: Sendable, Equatable {
    /// The dispatcher removed the row: the server applied it.
    case confirmed
    /// Durable and owed: not handed off (no path), or still waiting for a pass.
    case queued
}

/// A Notebook-screen note edit's result.
public enum NotebookEditResult: Sendable {
    case confirmed(NotebookEntry)
    case queued
}

// MARK: - Journal

/// The state of one journal row, read back from a FRESH context (a held
/// `@Model` does not see the dispatcher's later save).
enum NotebookRowState: Sendable, Equatable {
    /// Gone: only the dispatcher deletes a Notebook-screen row, and only on an
    /// applied outcome (`SyncStore.deleteMutation`). A quarantined row stays.
    case applied
    case queued
    case failed(String)
    case held(String)
}

/// A `Sendable` view of one notebook-family row of this account.
struct NotebookJournalRow: Sendable {
    let mutationId: String
    let kind: MutationKind?
    let status: MutationStatus
    let lastError: String?
    let createdAt: Date
    /// A note edit (a `notebookWrite` carrying an entry id) and its text.
    let editEntryId: String?
    let editContent: String?
    /// A delete and the server entry it addresses.
    let deleteEntryId: String?

    /// A delete whose fate is still open: queued, in flight, or failed for a
    /// reason the server may still get past. A refusal (404/400/403) or a held
    /// row is settled against the reader, so the entry comes back.
    var isOpenDelete: Bool {
        guard deleteEntryId != nil else { return false }
        switch status {
        case .pending, .inflight: return true
        case .failed: return !NotebookFailureCode.isRefusal(lastError)
        case .quarantined: return false
        }
    }
}

/// This account's notebook rows in the shared `PendingMutation` journal.
///
/// Write side: APPEND ONLY. A row is inserted in its own save and never
/// rewritten or deleted here, so no code path writes back a snapshot of the
/// queue taken before an `await`, and a row the dispatcher has in flight is
/// never touched. A later edit of the same entry is a later row in the same
/// causal stream (`entry:<id>`), sent after it.
struct NotebookJournal: Sendable {
    let container: ModelContainer
    let accountId: String

    static let kinds: Set<String> = [
        MutationKind.notebookWrite.rawValue, MutationKind.highlightWrite.rawValue,
        MutationKind.notebookDelete.rawValue, MutationKind.savedToggle.rawValue,
    ]

    @discardableResult
    func append<P: Encodable>(_ kind: MutationKind, _ payload: P, heldAs code: String? = nil) throws -> String {
        let context = ModelContext(container)
        let row = try PendingMutation.make(userId: accountId, kind: kind, payload: payload)
        if let code {
            row.statusRaw = MutationStatus.quarantined.rawValue
            row.lastError = code
        }
        context.insert(row)
        try context.save()
        return row.mutationId
    }

    func state(of mutationId: String) throws -> NotebookRowState {
        var descriptor = FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.mutationId == mutationId })
        descriptor.fetchLimit = 1
        guard let row = try ModelContext(container).fetch(descriptor).first else { return .applied }
        switch row.status {
        case .pending, .inflight: return .queued
        case .failed: return .failed(row.lastError ?? NotebookFailureCode.unknown)
        case .quarantined: return .held(row.lastError ?? NotebookFailureCode.unknown)
        }
    }

    /// This account's notebook-family rows, oldest first.
    func rows() throws -> [NotebookJournalRow] {
        let account = accountId
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == account },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        return try ModelContext(container).fetch(descriptor)
            .filter { Self.kinds.contains($0.kindRaw) }
            .map(Self.snapshot)
    }

    private static func snapshot(_ row: PendingMutation) -> NotebookJournalRow {
        let edit = row.kind == .notebookWrite ? try? row.decodePayload(as: NotebookWritePayload.self) : nil
        let delete = row.kind == .notebookDelete ? try? row.decodePayload(as: NotebookDeletePayload.self) : nil
        return NotebookJournalRow(
            mutationId: row.mutationId, kind: row.kind, status: row.status, lastError: row.lastError,
            createdAt: row.createdAt, editEntryId: edit?.entryId, editContent: edit?.entryId == nil ? nil : edit?.content,
            deleteEntryId: delete?.serverEntryId
        )
    }
}

/// The `{bookId, saved}` row `SyncEngine` dispatches for ``MutationKind/savedToggle``.
///
/// Mirrored rather than imported (EngagementFeature does not depend on
/// SyncEngine), like `ReviewGradeJournalPayload`; `NotebookUnifiedOutboxTests`
/// decodes a journaled row as `SyncEngine.SavedTogglePayload` to pin the two.
struct NotebookSavedToggleJournalPayload: Codable, Sendable, Equatable {
    let bookId: String
    let saved: Bool
}

// MARK: - Legacy queue (WP-NOTE-02 / WP-READTIME-01 builds)

/// Kinds the retired `CachedKeyValue` queue held. Decode-only now: the queue is
/// migrated into `PendingMutation` once (``NotebookLegacyQueue``).
enum PendingMutationKind: String, Codable {
    case editEntry
    case deleteEntry
    case savedToggle
}

/// A row of the retired JSON queue, kept so a blob an earlier build wrote can
/// still be read and migrated.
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

    /// The ceiling the retired queue applied. A legacy row at it was parked.
    static let retryCeiling = 5

    var attempts: Int { attemptCount ?? 0 }
    var isBlocked: Bool { attempts >= Self.retryCeiling }

    /// A row the old build parked because its contract could not express it.
    /// The WP-NOTE-02 code (`route_unavailable`) is still recognised.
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
}

/// Moves the retired `notebook.pendingMutations.<accountId>` queue into
/// `PendingMutation`, once, with read-back.
///
/// - The key is removed only after every row has been re-read from a fresh
///   context and matches what was journaled. A crash in between leaves the key,
///   and the next run skips rows already journaled (their `mutationId` is
///   derived from the legacy row id), so nothing is doubled or lost.
/// - An undecodable blob is left byte-for-byte and reported ``State/unreadable``:
///   unknown, never `[]`.
/// - A row the old build parked as terminal stays held unless the W1 contract
///   can now express it (a first-class id); a derived id stays parked.
enum NotebookLegacyQueue {
    enum State: Sendable, Equatable {
        case absent
        case migrated(Int)
        /// The blob is kept untouched; what it holds is unknown.
        case unreadable
        /// A journal write or the read-back failed; the key is kept for next time.
        case failed
    }

    static func mutationId(accountId: String, legacyId: String) -> String {
        "notebook.legacy.\(accountId).\(legacyId)"
    }

    static func migrate(container: ModelContainer, accountId: String) -> State {
        let key = NotebookCacheKey.pendingMutations(accountId)
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        guard let blob = try? context.fetch(descriptor).first else { return .absent }
        guard let legacy = try? JSONCoding.decoder.decode([PendingNotebookMutation].self, from: Data(blob.value.utf8)) else {
            return .unreadable
        }
        do {
            var expected: [String: (kind: String, payload: String)] = [:]
            for row in legacy {
                let journaled = try journalRow(for: row, accountId: accountId)
                expected[journaled.mutationId] = (journaled.kindRaw, journaled.payloadJSON)
                let id = journaled.mutationId
                var existing = FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.mutationId == id })
                existing.fetchLimit = 1
                if try context.fetch(existing).isEmpty { context.insert(journaled) }
            }
            try context.save()
            // Read back from a fresh context before the only other copy goes.
            let check = ModelContext(container)
            for (id, row) in expected {
                var lookup = FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.mutationId == id })
                lookup.fetchLimit = 1
                guard let found = try check.fetch(lookup).first, found.userId == accountId,
                      found.kindRaw == row.kind, sameJSON(found.payloadJSON, row.payload) else { return .failed }
            }
            guard let stale = try check.fetch(descriptor).first else { return .failed }
            check.delete(stale)
            try check.save()
            return .migrated(legacy.count)
        } catch {
            return .failed
        }
    }

    /// Equal as JSON values. Key order is not part of the value: two encodes of
    /// one payload may order keys differently.
    private static func sameJSON(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = try? JSONSerialization.jsonObject(with: Data(lhs.utf8)) as? NSDictionary,
              let right = try? JSONSerialization.jsonObject(with: Data(rhs.utf8)) as? NSDictionary else { return false }
        return left == right
    }

    private static func journalRow(for row: PendingNotebookMutation, accountId: String) throws -> PendingMutation {
        let id = mutationId(accountId: accountId, legacyId: row.id)
        let held: String?
        let journaled: PendingMutation
        switch row.kind {
        case .editEntry:
            let entryId = row.entryId ?? ""
            journaled = try PendingMutation.make(
                mutationId: id, userId: accountId, kind: .notebookWrite,
                payload: NotebookWritePayload(
                    entryId: entryId, bookId: row.bookId ?? "", chapterId: "", type: "note",
                    content: row.updateContent, tags: row.updateTags
                ),
                createdAt: row.createdAt
            )
            held = entryId.isEmpty ? NotebookFailureCode.heldMissingField
                : NotebookEntryID.isFirstClassNote(entryId) ? exhaustedOrNil(row) : NotebookFailureCode.heldUnrepresentable
        case .deleteEntry:
            let entryId = row.entryId ?? ""
            journaled = try PendingMutation.make(
                mutationId: id, userId: accountId, kind: .notebookDelete,
                payload: NotebookDeletePayload(serverEntryId: entryId), createdAt: row.createdAt
            )
            held = entryId.isEmpty ? NotebookFailureCode.heldMissingField
                : NotebookEntryCapability.isDeletableId(entryId) ? exhaustedOrNil(row) : NotebookFailureCode.heldUnrepresentable
        case .savedToggle:
            journaled = try PendingMutation.make(
                mutationId: id, userId: accountId, kind: .savedToggle,
                payload: NotebookSavedToggleJournalPayload(bookId: row.bookId ?? "", saved: row.savedValue ?? false),
                createdAt: row.createdAt
            )
            held = row.bookId == nil || row.savedValue == nil ? NotebookFailureCode.heldMissingField : exhaustedOrNil(row)
        }
        if let held {
            journaled.statusRaw = MutationStatus.quarantined.rawValue
            journaled.lastError = held
        }
        return journaled
    }

    /// A representable row the old queue had parked after transient failures is
    /// held at the ceiling, where Try Again can re-arm it. A row the old build
    /// parked only because its contract was missing is released.
    private static func exhaustedOrNil(_ row: PendingNotebookMutation) -> String? {
        row.isBlocked && !row.isBlockedByContract ? NotebookFailureCode.heldRetryExhausted : nil
    }
}

// MARK: - Cache keys

/// Every durable notebook key is account-scoped. A cache row written for account
/// A is unreachable from account B's namespace, so a sign-out/sign-in can never
/// show one reader another reader's notes (CF-023).
enum NotebookCacheKey {
    static func entries(_ accountId: String) -> String { "notebook.entries.\(accountId)" }
    static func savedBookIds(_ accountId: String) -> String { "notebook.savedBookIds.\(accountId)" }
    /// The RETIRED queue's key, read once by ``NotebookLegacyQueue``.
    static func pendingMutations(_ accountId: String) -> String {
        "notebook.pendingMutations.\(accountId)"
    }
}

// MARK: - Failure codes

/// Closed, privacy-safe failure codes. User content, tokens, and server messages
/// never enter these strings.
enum NotebookFailureCode {
    /// What the retired queue wrote for a write its contract could not express.
    static let unrepresentable = "notebook.failure.unrepresentable_on_deployed_contract"
    /// What WP-NOTE-02 wrote for the same terminal refusal. Read, never written.
    static let legacyRouteUnavailable = "notebook.failure.route_unavailable"
    static let unknown = "notebook.failure.unknown"

    // The codes `SyncEngine` writes on the shared journal (`MutationQuarantineReason`
    // / `MutationFailureCode`), which rows journaled here must carry verbatim.
    static let heldUnrepresentable = "sync.quarantine.unrepresentable_on_deployed_contract"
    static let heldRetryExhausted = "sync.quarantine.terminal_retry_exhausted"
    static let heldMissingField = "sync.quarantine.missing_required_field"
    static let offline = "sync.failure.offline"

    /// The server answered and said no (400/403/404): settled against the write,
    /// unlike a transient failure the next pass may get past.
    static func isRefusal(_ code: String?) -> Bool {
        ["sync.failure.invalid_input", "sync.failure.not_found", "sync.failure.forbidden"].contains(code ?? "")
    }

    /// The error a journal code stands for, so a caller renders the same
    /// treatment it would for the request itself.
    static func error(for code: String) -> Error {
        switch code {
        case offline: return AppError.offline
        case "sync.failure.not_found": return AppError.notFound
        case "sync.failure.forbidden": return AppError.forbidden
        case "sync.failure.invalid_input": return AppError.invalidInput("notebook.write.refused")
        case "sync.failure.authentication": return AppError.unauthenticated
        case heldUnrepresentable: return NotebookMutationError.unsupportedByDeployedAPI
        default: return AppError.server(code: "notebook.write.not_saved", message: "", requestId: nil)
        }
    }
}

// MARK: - Local overlay

extension NotebookEntry {
    /// A copy showing text the reader typed but the server has not accepted.
    ///
    /// `updatedAt` is deliberately left alone: the timestamp describes the last
    /// *server* state, and bumping it here would dress an unsaved edit up as a
    /// fresh save. The unsaved marker comes from the journal, not from this value.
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
            tags: tags ?? self.tags,
            mutable: mutable
        )
    }
}
