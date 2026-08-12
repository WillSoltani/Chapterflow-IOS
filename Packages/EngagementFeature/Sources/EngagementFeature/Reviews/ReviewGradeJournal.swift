import Foundation
import Persistence
import SwiftData

// MARK: - Payload

/// Wire shape of a journaled review grade.
///
/// Deliberately identical to `SyncEngine.ReviewGradePayload` (`{cardId, rating}`)
/// so a row written here drains through the shared `SyncEngine` dispatcher on
/// reconnect/foreground with no translation — the same arrangement
/// `LiveReaderRepository` uses for `progressCursor`. EngagementFeature does not
/// depend on SyncEngine, so the shape is mirrored rather than imported; the
/// `reviewGradeJournalPayloadMatchesSyncEngine` test pins the two together.
struct ReviewGradeJournalPayload: Codable, Sendable, Equatable {
    let cardId: String
    let rating: Int
}

// MARK: - Row

/// A `Sendable` snapshot of one journaled grade. `PendingMutation` is a
/// SwiftData `@Model` and must not cross an actor boundary.
///
/// It carries identity only — no rating. Nothing in this package dispatches a
/// journaled grade, so nothing here needs the wire body: the row exists to be
/// counted, attributed to a card, and handed to `SyncEngine`.
struct ReviewGradeJournalRow: Sendable, Equatable {
    let mutationID: String
    let cardID: String
}

// MARK: - ReviewGradeJournal

/// Account-scoped access to review grades held in the **shared** durable
/// mutation journal (`PendingMutation`, kind `.reviewGrade`).
///
/// This replaces the feature-local `PendingReviewGrade` outbox, which had no
/// `userId` column at all: every repository instance fetched *every* queued
/// grade on the device, so account B signing in after account A replayed A's
/// grades under B's token (CF-021). Every query here is predicated on
/// `userId == accountID`, so an account can only ever see and drain its own.
///
/// Rows are addressed by a stable `mutationId`, which is also the request's
/// `Idempotency-Key`: minted once when the grade is made and reused verbatim on
/// every retry and relaunch.
///
/// ### This type writes and reads; it never dispatches
///
/// `PendingMutation` has exactly ONE dispatcher: `SyncEngine`, whose
/// `reviewGrade` case has always POSTed `/book/me/reviews/{cardId}` and whose
/// `SyncStore.fetchPendingMutations` claims every non-quarantined row for the
/// account. A second drainer here would race it — both would POST the same row,
/// and the deployed route dedupes only inside a 5 s window, so the grade would be
/// applied twice and the card's FSRS schedule advanced twice. So this journal
/// deliberately exposes no send, delete, or failure-recording API: rows are
/// enqueued and observed, and the engine settles them.
///
/// What the engine settled is not guessed at from what the rows look like
/// afterwards — see ``acknowledgedCardIDs()``. The engine writes its verdict
/// down as it receives it, and this reads that.
struct ReviewGradeJournal: Sendable {

    /// The shared store. `nil` in previews/tests with no durable persistence.
    let container: ModelContainer?
    /// The signed-in account. Durable user work is never stored unscoped.
    let accountID: String?

    private static let kindRaw = MutationKind.reviewGrade.rawValue
    private static let quarantinedRaw = MutationStatus.quarantined.rawValue

    /// Whether a grade made now can be recorded durably.
    var isAvailable: Bool {
        guard container != nil, let accountID else { return false }
        return !accountID.isEmpty
    }

    // MARK: Identity

    /// The stable identity for one grade: account, card, this repository
    /// instance, and a per-instance sequence number.
    ///
    /// Deterministic and never a shared literal — two grades of the same card
    /// (a genuine re-review days later) get distinct ids, while every retry of
    /// one grade reuses the id persisted with its row.
    static func mutationID(
        accountID: String,
        cardID: String,
        instanceID: String,
        sequence: UInt64
    ) -> String {
        "review-grade.\(accountID).\(cardID).\(instanceID).\(sequence)"
    }

    // MARK: Writes

    /// Records the grade durably. Throws if there is nowhere to record it —
    /// the caller must not report the grade as saved when this throws.
    func enqueue(mutationID: String, cardID: String, rating: Int) throws {
        guard let container, let accountID, !accountID.isEmpty else {
            throw ReviewGradeJournalUnavailable()
        }
        let context = ModelContext(container)
        let mutation = try PendingMutation.make(
            mutationId: mutationID,
            userId: accountID,
            kind: .reviewGrade,
            payload: ReviewGradeJournalPayload(cardId: cardID, rating: rating)
        )
        context.insert(mutation)
        try context.save()
    }

    // MARK: Reads

    // A row-presence lookup used to live here, documented as "absent means the
    // server has it". That is the fallacy this package now closes — a row is also
    // absent from the drainable set when it was REFUSED — and it had no callers,
    // so it is gone rather than left as a trap. What the server said is read from
    // ``acknowledgedCardIDs()``.

    /// This account's drainable grades, oldest first, quarantine excluded.
    func pendingRows() -> [ReviewGradeJournalRow] {
        rows(quarantined: false)
    }

    /// This account's quarantined grades — held, surfaced, never retried.
    func heldRows() -> [ReviewGradeJournalRow] {
        rows(quarantined: true)
    }

    // MARK: Acknowledgements

    /// Cards the **dispatcher** recorded as applied by the server.
    ///
    /// This is not inferred from the journal, and it must never be: a row leaves
    /// the drainable set both when the server accepts it (deleted) and when it is
    /// refused (quarantined), so absence is not agreement. The dispatcher writes
    /// the verdict down as it receives it — in the same save that removes or holds
    /// the row — and this reads that record back. Which component triggered the
    /// drain is irrelevant, which is the point: a pass started by reachability,
    /// by a background refresh, or by another feature entirely leaves exactly the
    /// record a pass this repository asked for would.
    func acknowledgedCardIDs() -> Set<String> {
        guard let container, let accountID, !accountID.isEmpty else { return [] }
        return MutationOutcomeLedger.appliedSubjects(
            userId: accountID, kind: .reviewGrade, in: ModelContext(container)
        )
    }

    /// Drops the acknowledgements a fresh server deck has accounted for.
    ///
    /// The record exists to bridge one gap: between the server applying a grade
    /// and this device reading back the schedule that grade produced. A deck read
    /// closes that gap for every card it can answer for, so the record has done
    /// its job and is removed rather than left to accumulate.
    func consumeAcknowledgements(cardIDs: Set<String>) {
        guard let container, let accountID, !accountID.isEmpty, !cardIDs.isEmpty else { return }
        let context = ModelContext(container)
        MutationOutcomeLedger.stageConsume(
            userId: accountID, kind: .reviewGrade, subjectIds: cardIDs, in: context
        )
        try? context.save()
    }

    /// Grades queued by an app build that predates account scoping.
    ///
    /// `PendingReviewGrade` carries no `userId`, so a row on disk cannot be
    /// attributed to any account. Replaying it would post one reader's grade
    /// under whoever happens to be signed in — the exact failure this package
    /// closes. The rows are therefore held and counted, never replayed and
    /// never deleted, matching the repo-wide quarantine posture.
    func legacyUnattributedCount() -> Int {
        guard let container else { return 0 }
        let context = ModelContext(container)
        return (try? context.fetchCount(FetchDescriptor<PendingReviewGrade>())) ?? 0
    }

    // MARK: Private

    private func rows(quarantined: Bool) -> [ReviewGradeJournalRow] {
        guard let container, let accountID, !accountID.isEmpty else { return [] }
        let uid = accountID
        let kind = Self.kindRaw
        let held = Self.quarantinedRaw
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: quarantined
                ? #Predicate { $0.userId == uid && $0.kindRaw == kind && $0.statusRaw == held }
                : #Predicate { $0.userId == uid && $0.kindRaw == kind && $0.statusRaw != held },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        let context = ModelContext(container)
        guard let results = try? context.fetch(descriptor) else { return [] }
        return results.compactMap { mutation in
            guard let payload = try? mutation.decodePayload(as: ReviewGradeJournalPayload.self) else {
                return nil
            }
            return ReviewGradeJournalRow(
                mutationID: mutation.mutationId,
                cardID: payload.cardId
            )
        }
    }
}

// MARK: - Errors

/// There is no durable, account-scoped home for a grade right now.
struct ReviewGradeJournalUnavailable: Error, Equatable {}
