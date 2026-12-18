import Foundation
import SwiftData

// MARK: - DispatchOutcomeClass

/// Explicit per-dispatch outcome classification (WP-SYNC-03 / AMEND-SYNC-03).
///
/// Every drained mutation resolves to exactly one of these. **Only
/// ``applied``/``alreadyApplied`` may remove a journal entry** — every other
/// class retains the durable row. A non-applied class also *blocks* later
/// mutations in the same causal stream from dispatching this pass.
///
/// It lives in Persistence rather than in SyncEngine because the durable record
/// of an outcome (``MutationOutcomeLedger``) is written by the dispatcher and
/// read by the feature that owns the work — two packages that never import each
/// other. One vocabulary, stored verbatim; a reader must never have to translate
/// between a dispatcher's word for "applied" and its own.
public enum DispatchOutcomeClass: String, Sendable, Equatable, Codable, CaseIterable {
    /// Server applied the mutation; the row is removed.
    case applied
    /// Server proved the mutation was already applied; the row is removed.
    case alreadyApplied = "already_applied"
    /// A retryable failure. The row is held as `failed` and retried on a later pass.
    case retryable
    /// The terminal retry ceiling was crossed. The row is moved to quarantine
    /// (held, counted, no longer retried).
    case terminal
    /// The row is structurally undispatchable (unknown kind, malformed payload,
    /// missing field, unsupported version); held in quarantine.
    case quarantined
    /// Authentication failed; the drain pauses. The row is retained and the user
    /// must re-authenticate before it is retried. Not success, not deletion.
    case authPause

    /// Whether this outcome removed the journal entry.
    public var didRemoveEntry: Bool {
        self == .applied || self == .alreadyApplied
    }

    /// Whether this outcome is final for the mutation that produced it.
    ///
    /// ``retryable`` and ``authPause`` are not: the row is still owed and the
    /// journal row itself says so. Only settled outcomes are worth recording —
    /// see ``MutationOutcomeLedger``.
    public var isSettled: Bool {
        switch self {
        case .applied, .alreadyApplied, .terminal, .quarantined: return true
        case .retryable, .authPause: return false
        }
    }
}

// MARK: - MutationOutcomeRecord

/// What the server said about one unit of durable user work.
///
/// Written by the party that RECEIVED the answer — the dispatch path — and read
/// by whoever needs it afterwards, whichever component happened to trigger the
/// drain that carried it.
public struct MutationOutcomeRecord: Sendable, Equatable, Codable {
    /// The journal row this outcome belongs to. Retained after the row itself is
    /// gone, so an outcome stays attributable to the exact mutation that earned it.
    public let mutationId: String
    /// The dispatcher's own word for what happened.
    public let outcome: DispatchOutcomeClass
    /// When the dispatcher recorded it.
    public let recordedAt: Date

    public init(mutationId: String, outcome: DispatchOutcomeClass, recordedAt: Date = Date()) {
        self.mutationId = mutationId
        self.outcome = outcome
        self.recordedAt = recordedAt
    }

    /// Whether the server has this work. A reader must never conclude this from
    /// a journal row's *absence*: a row also leaves the pending set when it is
    /// quarantined, which is a rejection, not an acknowledgement.
    public var wasApplied: Bool { outcome.didRemoveEntry }
}

// MARK: - MutationOutcomeSubject

/// Who is asking, about which kind of work, about which thing.
///
/// The address a settled outcome is filed under. A mutation id cannot serve as
/// one: the producer mints it, hands the row over, and by the time it wants an
/// answer the row — the only place that id was written down — is gone.
public struct MutationOutcomeSubject: Sendable, Equatable {
    /// The account that owns the work. Nothing is ever read across this boundary.
    public let userId: String
    /// The kind of work, so one owner's questions never collide with another's.
    public let kind: MutationKind
    /// The thing the owner knows it by — a review grade's card id.
    public let subjectId: String

    public init(userId: String, kind: MutationKind, subjectId: String) {
        self.userId = userId
        self.kind = kind
        self.subjectId = subjectId
    }
}

// MARK: - MutationOutcomeLedger

/// The durable record of what the server said about each mutation.
///
/// ### Why this exists
///
/// A ``PendingMutation`` row describes work that is still owed. It is deleted the
/// moment the server acknowledges it, and quarantined when it is rejected — so a
/// reader who learns outcomes by *diffing the journal* cannot tell an
/// acknowledgement from a rejection, and learns nothing at all about a drain it
/// did not itself observe. Both mistakes end the same way: work applied twice, or
/// a rejected write recorded as done.
///
/// So the acknowledgement is written down by the party that receives it. The
/// dispatcher stages a record in the SAME save that removes or quarantines the
/// row, and any later reader — this process or the next one, this component or
/// another — reads the same fact.
///
/// ### What is recorded
///
/// Only *settled* outcomes (``DispatchOutcomeClass/isSettled``), and only for
/// mutations whose kind declares a **subject**: the identity a later reader keys
/// on (a review grade's card id). Unsettled work needs no record — its journal
/// row is the record. A kind with no reader records nothing, so the ledger cannot
/// grow into a log of things nobody asks about.
///
/// ### Lifetime
///
/// An *acknowledgement* is consumed by the reader that acts on it — for review
/// grades, the next authoritative deck read, which supersedes it. A *rejection*
/// is not: it describes a row that is still on disk, held in quarantine, so it
/// lives exactly as long as that row and is replaced if the same subject is
/// queued again. Records are account-scoped and are erased with the account
/// (``UserDataWipe/wipe(userId:context:)``), while sign-out retains them for the
/// same reason it retains the outbox.
///
/// ### Storage
///
/// ``CachedKeyValue``, keyed `sync.outcome.<userId>.<kind>.<subject>`. This is the
/// same durable primitive the confirmed-create receipt already uses, so recording
/// an outcome adds no schema version and stages into the caller's existing save.
///
/// Every function here **stages** and never saves: the caller owns the
/// transaction, which is the whole point — the record and the journal change land
/// together or not at all.
public enum MutationOutcomeLedger {

    // MARK: Keys

    private static let namespace = "sync.outcome"

    /// All of one account's outcome records, whatever the kind.
    public static func accountPrefix(userId: String) -> String {
        "\(namespace).\(userId)."
    }

    /// One account's outcome records for a single kind of work.
    public static func kindPrefix(userId: String, kind: MutationKind) -> String {
        "\(accountPrefix(userId: userId))\(kind.rawValue)."
    }

    /// The key one subject's outcome is recorded under.
    ///
    /// Keyed by subject rather than by mutation id because that is the question a
    /// reader asks: "what happened to my grade of *this card*". A later mutation
    /// for the same subject supersedes the earlier record — which is correct, and
    /// the record still names the mutation it came from.
    public static func key(for subject: MutationOutcomeSubject) -> String {
        let prefix = kindPrefix(userId: subject.userId, kind: subject.kind)
        return "\(prefix)\(subject.subjectId)"
    }

    // MARK: Write

    /// Stages the settled outcome for one mutation. Does not save.
    ///
    /// Unsettled outcomes are ignored: the journal row is already the durable
    /// statement that the work is still owed, and writing a second one would let
    /// the two disagree.
    public static func stage(
        _ outcome: DispatchOutcomeClass,
        mutationId: String,
        for subject: MutationOutcomeSubject,
        in context: ModelContext,
        now: Date = Date()
    ) {
        guard outcome.isSettled, !subject.userId.isEmpty, !subject.subjectId.isEmpty else { return }
        let record = MutationOutcomeRecord(
            mutationId: mutationId, outcome: outcome, recordedAt: now
        )
        guard let data = try? JSONEncoder().encode(record),
              let json = String(data: data, encoding: .utf8) else { return }
        let key = key(for: subject)
        if let existing = fetchRow(key: key, in: context) {
            existing.value = json
            existing.updatedAt = now
            return
        }
        context.insert(CachedKeyValue(key: key, value: json))
    }

    // MARK: Read

    /// The outcome recorded for one subject, if the dispatcher has settled it.
    public static func record(
        for subject: MutationOutcomeSubject,
        in context: ModelContext
    ) -> MutationOutcomeRecord? {
        guard !subject.userId.isEmpty, !subject.subjectId.isEmpty else { return nil }
        return fetchRow(key: key(for: subject), in: context).flatMap(decode)
    }

    /// Every settled outcome this account has for one kind of work, by subject.
    public static func records(
        userId: String,
        kind: MutationKind,
        in context: ModelContext
    ) -> [String: MutationOutcomeRecord] {
        guard !userId.isEmpty else { return [:] }
        let prefix = kindPrefix(userId: userId, kind: kind)
        let descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        )
        guard let rows = try? context.fetch(descriptor) else { return [:] }
        return rows.reduce(into: [:]) { result, row in
            guard let record = decode(row) else { return }
            result[String(row.key.dropFirst(prefix.count))] = record
        }
    }

    /// The subjects this account has an *applied* acknowledgement for.
    ///
    /// A quarantined subject is deliberately absent: it was rejected, not applied,
    /// and the caller must keep treating that work as unfinished.
    public static func appliedSubjects(
        userId: String,
        kind: MutationKind,
        in context: ModelContext
    ) -> Set<String> {
        Set(records(userId: userId, kind: kind, in: context)
            .filter { $0.value.wasApplied }
            .keys)
    }

    // MARK: Consume

    /// Stages removal of the records for subjects a later authoritative read has
    /// accounted for. Does not save.
    public static func stageConsume(
        userId: String,
        kind: MutationKind,
        subjectIds: some Sequence<String>,
        in context: ModelContext
    ) {
        for subjectId in subjectIds where !userId.isEmpty && !subjectId.isEmpty {
            let subject = MutationOutcomeSubject(
                userId: userId, kind: kind, subjectId: subjectId
            )
            guard let row = fetchRow(key: key(for: subject), in: context) else { continue }
            context.delete(row)
        }
    }

    // MARK: Private

    private static func fetchRow(key: String, in context: ModelContext) -> CachedKeyValue? {
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private static func decode(_ row: CachedKeyValue) -> MutationOutcomeRecord? {
        guard let data = row.value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(MutationOutcomeRecord.self, from: data)
    }
}
