import Foundation
import Persistence
import SwiftData

// MARK: - Drain paging and counts (CL-076, CL-078)

/// A position in the journal's drain order: `createdAt`, then `mutationId`.
///
/// Two rows can share a `createdAt`, so the id is what makes the order total: a
/// page ends between two rows, never inside a tie.
struct SyncDrainCursor: Sendable, Equatable {
    let createdAt: Date
    let mutationId: String

    init(_ snapshot: SyncMutationSnapshot) {
        createdAt = snapshot.createdAt
        mutationId = snapshot.mutationId
    }
}

/// One read of the journal's status counts for an account.
struct OutboxCounts: Sendable, Equatable {
    /// Rows a pass may dispatch: pending, inflight and failed.
    let drainable: Int
    /// Rows held in quarantine, for any reason.
    let quarantined: Int
    /// The quarantined rows held at the retry ceiling: what a retry could land.
    let retryExhausted: Int
}

extension SyncStore {

    /// Rows per page of a drain pass.
    static let drainPageSize = 200

    /// Returns one page of this account's drainable rows in FIFO order.
    ///
    /// Starting a pass (`cursor == nil`) also re-arms held annotation creates whose
    /// chapter now resolves (``rearmResolvableHeldAnnotations(userId:)``) and resets
    /// rows a crashed drain left `inflight`, so every drain — session start,
    /// reconnect, foreground — replays them.
    ///
    /// - Parameter cursor: the last row of the previous page. Only rows strictly
    ///   after it are returned, so a pass cannot read the same row twice.
    func fetchPendingMutations(
        userId: String,
        after cursor: SyncDrainCursor? = nil,
        limit: Int = SyncStore.drainPageSize
    ) throws -> [SyncMutationSnapshot] {
        if cursor == nil {
            try prepareDrainPass(userId: userId)
        }
        var descriptor = FetchDescriptor<PendingMutation>(
            predicate: Self.drainablePage(userId: userId, after: cursor),
            sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.mutationId, comparator: .lexical)]
        )
        descriptor.fetchLimit = limit
        return try modelContext.fetch(descriptor).map { SyncMutationSnapshot(from: $0) }
    }

    private func prepareDrainPass(userId: String) throws {
        try rearmResolvableHeldAnnotations(userId: userId)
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
    }

    private static func drainablePage(
        userId: String,
        after cursor: SyncDrainCursor?
    ) -> Predicate<PendingMutation> {
        let quarantined = MutationStatus.quarantined.rawValue
        guard let cursor else {
            return #Predicate { $0.userId == userId && $0.statusRaw != quarantined }
        }
        let createdAt = cursor.createdAt, mutationId = cursor.mutationId
        return #Predicate {
            $0.userId == userId && $0.statusRaw != quarantined
                && ($0.createdAt > createdAt || ($0.createdAt == createdAt && $0.mutationId > mutationId))
        }
    }

    /// Counts the rows a pass may still dispatch: everything but quarantine.
    func countDrainableMutations(userId: String) throws -> Int {
        let quarantined = MutationStatus.quarantined.rawValue
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == userId && $0.statusRaw != quarantined }
        )
        return try modelContext.fetchCount(descriptor)
    }

    /// The counts the sync status publishes, read together.
    func outboxCounts(userId: String) throws -> OutboxCounts {
        OutboxCounts(
            drainable: try countDrainableMutations(userId: userId),
            quarantined: try countQuarantinedMutations(userId: userId),
            retryExhausted: try modelContext.fetchCount(
                FetchDescriptor(predicate: Self.retryExhausted(userId: userId))
            )
        )
    }

    /// This account's rows held at the retry ceiling. Structural reasons are
    /// excluded: re-sending those rows cannot succeed.
    private static func retryExhausted(userId: String) -> Predicate<PendingMutation> {
        let quarantined = MutationStatus.quarantined.rawValue
        let exhausted: String? = MutationQuarantineReason.terminalRetryExhausted.safeCode
        return #Predicate {
            $0.userId == userId && $0.statusRaw == quarantined && $0.lastError == exhausted
        }
    }

    /// Try Again (CL-078): returns every row held at the retry ceiling to `pending`
    /// with a fresh attempt budget. `mutationId` is unchanged.
    ///
    /// Each row's `terminal` verdict is withdrawn in the same save: the work is
    /// owed again, so a reader must not go on reporting it refused while it waits.
    /// The outcome the server gives next is recorded as any outcome is.
    @discardableResult
    func requeueRetryExhaustedMutations(userId: String) throws -> Int {
        let rows = try modelContext.fetch(FetchDescriptor(predicate: Self.retryExhausted(userId: userId)))
        for row in rows {
            stageWithdrawnVerdict(for: row)
            row.statusRaw = MutationStatus.pending.rawValue
            row.attemptCount = 0
            row.lastError = nil
        }
        if !rows.isEmpty { try saveOrRollback() }
        return rows.count
    }

    /// Removes this row's own verdict from the ledger. A record a later mutation
    /// of the same subject earned is a different fact and is left alone.
    private func stageWithdrawnVerdict(for row: PendingMutation) {
        guard let kind = row.kind,
              let subjectId = SyncMutationSnapshot(from: row).acknowledgementSubject else { return }
        let subject = MutationOutcomeSubject(userId: row.userId, kind: kind, subjectId: subjectId)
        guard MutationOutcomeLedger.record(for: subject, in: modelContext)?.mutationId == row.mutationId else {
            return
        }
        MutationOutcomeLedger.stageConsume(
            userId: row.userId, kind: kind, subjectIds: [subjectId], in: modelContext
        )
    }

    /// Returns an `inflight` row to `pending` with nothing else changed: no
    /// attempt spent, no error, no outcome. The server decided nothing (CL-073).
    func releaseInflight(mutationId: String) throws {
        guard let mutation = try fetchMutation(mutationId: mutationId) else { return }
        mutation.statusRaw = MutationStatus.pending.rawValue
        try saveOrRollback()
    }
}
