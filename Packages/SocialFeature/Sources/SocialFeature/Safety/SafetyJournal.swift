import Foundation
import Persistence
import SwiftData

// MARK: - Mirrored payloads

/// Wire shape of a journaled block/unblock.
///
/// Deliberately identical to `SyncEngine.SafetyBlockPayload` so a row written
/// here drains through the shared dispatcher with no translation. SocialFeature
/// does not depend on SyncEngine, so the shape is mirrored rather than imported;
/// `SafetyJournalPayloadPinTests` pins the two together.
struct SafetyBlockJournalPayload: Codable, Sendable, Equatable {
    let userId: String
    let blocked: Bool
}

/// Wire shape of a journaled moderation report. Mirrors
/// `SyncEngine.SafetyReportPayload`.
struct SafetyReportJournalPayload: Codable, Sendable, Equatable {
    let reportKey: String
    let targetUserId: String?
    let contentId: String?
    let contentType: String?
    let reason: String
    let details: String?
}

// MARK: - Rows

/// One block/unblock the user has asked for and the server has not settled.
struct SafetyBlockIntent: Sendable, Equatable {
    let mutationID: String
    let userID: String
    let blocked: Bool
    /// `true` once the row is held in quarantine — refused, still on disk, no
    /// longer retried.
    let isHeld: Bool
}

// MARK: - Delivery state

/// What the app can honestly say about one piece of queued safety work.
///
/// There is no `optimistic` case on purpose. Nothing here is allowed to read as
/// "the server has it" until the dispatcher has written down that it does.
public enum SafetyDeliveryState: Sendable, Equatable {
    /// Recorded durably on this device, not yet settled by the server.
    case queued
    /// The server applied it.
    case confirmed
    /// The server refused it, or it exhausted its retries. Held on disk; the
    /// user is told, and offered a retry.
    case failed
    /// Nothing durable was ever recorded — there is no such work.
    case unknown
}

// MARK: - SafetyJournal

/// Account-scoped access to safety work held in the **shared** durable mutation
/// journal (`PendingMutation`, kinds `.safetyBlock` / `.safetyReport`).
///
/// ### This type writes and reads; it never dispatches
///
/// `PendingMutation` has exactly one dispatcher, `SyncEngine`. A second drainer
/// here would race it and double-post. So this exposes no send and no delete:
/// rows are enqueued and observed, and the engine settles them.
///
/// What the engine settled is never inferred from what the rows look like
/// afterwards. A refused block leaves the pending set exactly as an accepted one
/// does, so "gone" would read as "done" — the precise mistake that turns a
/// rejected report into a green checkmark. The dispatcher writes its verdict into
/// ``MutationOutcomeLedger`` as it receives it, and this reads that back.
struct SafetyJournal: Sendable {

    /// The shared store. `nil` in previews/tests with no durable persistence.
    let container: ModelContainer?
    /// The signed-in account. Durable user work is never stored unscoped.
    let accountID: String?

    private static let blockKind = MutationKind.safetyBlock.rawValue
    private static let reportKind = MutationKind.safetyReport.rawValue
    private static let quarantinedRaw = MutationStatus.quarantined.rawValue

    /// Whether safety work asked for now can be recorded durably.
    var isAvailable: Bool {
        guard container != nil, let accountID else { return false }
        return !accountID.isEmpty
    }

    // MARK: Identity

    /// The stable identity for one block/unblock: account, target, this
    /// repository instance, and a per-instance sequence number.
    ///
    /// Deterministic and never a shared literal — blocking the same person again
    /// after an unblock is genuinely new work and gets a distinct id, while every
    /// retry of one block reuses the id persisted with its row, which is also the
    /// request's `Idempotency-Key`.
    static func blockMutationID(
        accountID: String,
        userID: String,
        instanceID: String,
        sequence: UInt64
    ) -> String {
        "safety-block.\(accountID).\(userID).\(instanceID).\(sequence)"
    }

    /// The stable identity for one report. `reportKey` already identifies the
    /// report uniquely, so it carries the whole identity.
    static func reportMutationID(accountID: String, reportKey: String) -> String {
        "safety-report.\(accountID).\(reportKey)"
    }

    /// A client-minted report identity: deterministic per instance, never shared.
    static func reportKey(instanceID: String, sequence: UInt64) -> String {
        "report.\(instanceID).\(sequence)"
    }

    // MARK: Writes

    /// Records a block or unblock durably. Throws if there is nowhere to record
    /// it — the caller must not report the action as taken when this throws.
    func enqueueBlock(mutationID: String, userID: String, blocked: Bool) throws {
        guard let container, let accountID, !accountID.isEmpty, !userID.isEmpty else {
            throw SafetyJournalUnavailable()
        }
        let context = ModelContext(container)
        let mutation = try PendingMutation.make(
            mutationId: mutationID,
            userId: accountID,
            kind: .safetyBlock,
            payload: SafetyBlockJournalPayload(userId: userID, blocked: blocked)
        )
        context.insert(mutation)
        try context.save()
    }

    /// Records a moderation report durably. Throws if there is nowhere to record
    /// it — the caller must not tell the user the report was filed.
    func enqueueReport(mutationID: String, payload: SafetyReportJournalPayload) throws {
        guard let container, let accountID, !accountID.isEmpty else {
            throw SafetyJournalUnavailable()
        }
        let context = ModelContext(container)
        let mutation = try PendingMutation.make(
            mutationId: mutationID,
            userId: accountID,
            kind: .safetyReport,
            payload: payload
        )
        context.insert(mutation)
        try context.save()
    }

    // MARK: Reads — durable intent

    /// Every block/unblock this account has asked for that the server has not
    /// settled, oldest first, including rows held in quarantine.
    ///
    /// Quarantined rows are INCLUDED deliberately. A refused block is still a
    /// block the user asked for; dropping it here would un-hide the person they
    /// blocked the moment the server said no, which is the one direction this
    /// feature must never fail in.
    func blockIntents() -> [SafetyBlockIntent] {
        guard let container, let accountID, !accountID.isEmpty else { return [] }
        let uid = accountID
        let kind = Self.blockKind
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.userId == uid && $0.kindRaw == kind },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        let context = ModelContext(container)
        guard let results = try? context.fetch(descriptor) else { return [] }
        return results.compactMap { mutation in
            guard let payload = try? mutation.decodePayload(as: SafetyBlockJournalPayload.self),
                  !payload.userId.isEmpty else { return nil }
            return SafetyBlockIntent(
                mutationID: mutation.mutationId,
                userID: payload.userId,
                blocked: payload.blocked,
                isHeld: mutation.statusRaw == Self.quarantinedRaw
            )
        }
    }

    /// Whether a report is still owed — its row is on disk, settled or not.
    func hasReportRow(reportKey: String) -> Bool {
        guard let container, let accountID, !accountID.isEmpty, !reportKey.isEmpty else {
            return false
        }
        let uid = accountID
        let kind = Self.reportKind
        let mutationID = Self.reportMutationID(accountID: accountID, reportKey: reportKey)
        var descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate {
                $0.userId == uid && $0.kindRaw == kind && $0.mutationId == mutationID
            }
        )
        descriptor.fetchLimit = 1
        let context = ModelContext(container)
        return ((try? context.fetch(descriptor))?.isEmpty == false)
    }

    // MARK: Reads — what the server said

    /// The state of one report, as the dispatcher recorded it.
    func reportState(reportKey: String) -> SafetyDeliveryState {
        state(kind: .safetyReport, subject: reportKey) {
            hasReportRow(reportKey: reportKey) ? .queued : .unknown
        }
    }

    /// What may honestly be said about blocking one person.
    ///
    /// This is the roster's rule (``delivery(for:owed:answer:cached:)``) applied
    /// to one person, and it is shared rather than restated on purpose: the
    /// partner-facing surfaces and the blocked-people list describe the SAME
    /// person at the same moment, so a second ordering here would have one of
    /// them say "Block received" while the other says "Unblocking".
    ///
    /// Owed work therefore speaks before a settled answer on both paths. A
    /// person can have an applied block from last week and a queued unblock from
    /// this morning; answering `.confirmed` there claims the server settled a
    /// question the user has already moved on from, and in the re-block
    /// direction it claims the server holds a block it has never been sent.
    ///
    /// `block:` and `unblock:` are separate subjects — opposite facts that must
    /// not overwrite each other — so among settled answers the newer one wins.
    ///
    /// With no record and nothing owed, the account's cached authoritative list
    /// answers: it is the server's own statement of who this account blocks, and
    /// it is what the acknowledgement was retired in favour of. Saying `.unknown`
    /// there would under-report a block the server demonstrably holds.
    func blockState(userID: String) -> SafetyDeliveryState {
        guard container != nil, accountID?.isEmpty == false, !userID.isEmpty else {
            return .unknown
        }
        // `blockIntents()` is oldest first, so the last row about this person is
        // the last thing the user asked for.
        return delivery(
            for: userID,
            owed: blockIntents().last { $0.userID == userID },
            answer: latestBlockAnswers()[userID],
            cached: cachedServerBlockedUserIDs()
        )
    }

    /// Drops the block answers a fresh authoritative block-list read has
    /// accounted for, so the record cannot outlive the gap it exists to bridge
    /// (a block lifted on another device would otherwise stay in force here
    /// forever).
    ///
    /// The caller decides who qualifies, and the bar is high: an acknowledgement
    /// is the only durable evidence of a block whose row the dispatcher has
    /// already deleted, so it may be retired only once a list that AGREES with it
    /// is itself durable. See `LiveSocialRepository.reconcile(serverBlockList:)`.
    func consumeBlockAcknowledgements(userIDs: some Sequence<String>) {
        guard let container, let accountID, !accountID.isEmpty else { return }
        let subjects = userIDs.flatMap { ["block:\($0)", "unblock:\($0)"] }
        guard !subjects.isEmpty else { return }
        let context = ModelContext(container)
        MutationOutcomeLedger.stageConsume(
            userId: accountID, kind: .safetyBlock, subjectIds: subjects, in: context
        )
        try? context.save()
    }

    // MARK: Private

    private func state(
        kind: MutationKind,
        subject: String,
        whenUnrecorded: () -> SafetyDeliveryState
    ) -> SafetyDeliveryState {
        guard let container, let accountID, !accountID.isEmpty, !subject.isEmpty else {
            return .unknown
        }
        let outcomeSubject = MutationOutcomeSubject(
            userId: accountID, kind: kind, subjectId: subject
        )
        guard let record = MutationOutcomeLedger.record(
            for: outcomeSubject, in: ModelContext(container)
        ) else {
            return whenUnrecorded()
        }
        return record.wasApplied ? .confirmed : .failed
    }
}

// MARK: - Errors

/// There is no durable, account-scoped home for this safety action right now.
struct SafetyJournalUnavailable: Error, Equatable {}

// MARK: - Supporting types

/// The most recent settled answer about blocking one person.
struct LatestBlockAnswer {
    let blocked: Bool
    let applied: Bool
    let recordedAt: Date
}
