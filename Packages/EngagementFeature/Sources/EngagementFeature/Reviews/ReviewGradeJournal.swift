import Foundation
import CoreKit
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
struct ReviewGradeJournalRow: Sendable, Equatable {
    let mutationID: String
    let cardID: String
    let rating: Int
    let attemptCount: Int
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
struct ReviewGradeJournal: Sendable {

    /// The shared store. `nil` in previews/tests with no durable persistence.
    let container: ModelContainer?
    /// The signed-in account. Durable user work is never stored unscoped.
    let accountID: String?

    private static let kindRaw = MutationKind.reviewGrade.rawValue
    private static let quarantinedRaw = MutationStatus.quarantined.rawValue

    /// Mirrors `SyncStore.defaultTerminalRetryCeiling` so a grade drained by
    /// either dispatcher reaches quarantine after the same number of attempts.
    static let terminalRetryCeiling = 8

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

    /// Removes a grade the server has acknowledged. Only an applied grade is
    /// ever removed; a failure holds the row.
    func remove(mutationID: String) throws {
        guard let container else { return }
        let context = ModelContext(container)
        guard let row = try fetchRow(mutationID: mutationID, in: context) else { return }
        context.delete(row)
        try context.save()
    }

    /// Records a failed attempt, quarantining the row once it crosses the
    /// terminal ceiling. The row is never deleted either way.
    /// - Returns: `true` when the row moved into quarantine.
    @discardableResult
    func recordFailure(mutationID: String, code: String) -> Bool {
        guard let container else { return false }
        let context = ModelContext(container)
        let found: PendingMutation?? = try? fetchRow(mutationID: mutationID, in: context)
        guard let row = found ?? nil else { return false }
        let attempts = row.attemptCount + 1
        row.attemptCount = attempts
        if attempts >= Self.terminalRetryCeiling {
            row.statusRaw = Self.quarantinedRaw
            row.lastError = "sync.quarantine.terminal_retry_exhausted"
        } else {
            row.statusRaw = MutationStatus.failed.rawValue
            row.lastError = code
        }
        try? context.save()
        return attempts >= Self.terminalRetryCeiling
    }

    // MARK: Reads

    /// This account's drainable grades, oldest first, quarantine excluded.
    func pendingRows() -> [ReviewGradeJournalRow] {
        rows(quarantined: false)
    }

    /// This account's quarantined grades — held, surfaced, never retried.
    func heldRows() -> [ReviewGradeJournalRow] {
        rows(quarantined: true)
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
                cardID: payload.cardId,
                rating: payload.rating,
                attemptCount: mutation.attemptCount
            )
        }
    }

    private func fetchRow(mutationID: String, in context: ModelContext) throws -> PendingMutation? {
        let identifier = mutationID
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.mutationId == identifier }
        )
        return try context.fetch(descriptor).first
    }
}

// MARK: - Errors

/// There is no durable, account-scoped home for a grade right now.
struct ReviewGradeJournalUnavailable: Error, Equatable {}

// MARK: - Failure codes

/// Closed, privacy-safe codes recorded against a retained grade. No tokens,
/// identifiers, bodies or server messages ever enter these strings.
enum ReviewGradeFailureCode {
    static func code(for error: Error) -> String {
        guard let appError = error as? AppError else { return "review.failure.unknown" }
        switch appError {
        case .offline:                       return "review.failure.offline"
        case .unauthenticated, .reauthRequired: return "review.failure.authentication"
        case .forbidden:                     return "review.failure.forbidden"
        case .notFound:                      return "review.failure.not_found"
        case .rateLimited:                   return "review.failure.rate_limited"
        case .invalidInput:                  return "review.failure.invalid_input"
        case .server:                        return "review.failure.server"
        case .decoding:                      return "review.failure.response_decoding"
        case .verifierUnavailable:           return "review.failure.verifier_unavailable"
        }
    }
}
