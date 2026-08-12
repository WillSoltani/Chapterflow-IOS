import Foundation
import Persistence

// MARK: - Acknowledgement subject
//
// The identity a later reader uses to ask what the server said about a piece of
// its own work. A mutation id cannot serve: the producer mints it, hands the row
// to this engine, and by the time it wants an answer the row — and with it the
// only place that id was written down — is gone.

extension SyncMutationSnapshot {

    /// The subject a settled outcome for this mutation is recorded under, or
    /// `nil` when no reader can key on one.
    ///
    /// `nil` is the honest default, not an oversight: a settled outcome is
    /// recorded only where something reads it back. Giving a kind a subject here
    /// is the same act as giving it a reader — the ledger is a channel between
    /// the dispatcher and a specific owner of durable work, never a log of
    /// everything that ever drained.
    ///
    /// `reviewGrade`: the reviews deck must know that a card it can still see was
    /// already answered, because the schedule it would show is server truth this
    /// device has not read back yet.
    ///
    /// `safetyBlock` / `safetyReport`: the safety surfaces must be able to say
    /// what the SERVER did with a block or a report, and there is nowhere else to
    /// learn it. A block's row leaves the pending set whether the server accepted
    /// it or refused it, and telling a user their report was received when it was
    /// rejected is exactly the false success this ledger exists to prevent.
    ///
    /// A block subject is direction-qualified (`block:` / `unblock:`) because the
    /// two answers are opposite facts about the same person and must not overwrite
    /// each other under one key.
    ///
    /// Every other kind's owner reconciles from its own authoritative read (a book
    /// state, a notebook listing) and needs nothing from here.
    var acknowledgementSubject: String? {
        guard let kind else { return nil }
        switch kind {
        case .reviewGrade:
            guard let cardId = try? decodePayload(as: ReviewGradePayload.self).cardId,
                  !cardId.isEmpty else { return nil }
            return cardId
        case .safetyBlock:
            guard let payload = try? decodePayload(as: SafetyBlockPayload.self),
                  !payload.userId.isEmpty else { return nil }
            return "\(payload.blocked ? "block" : "unblock"):\(payload.userId)"
        case .safetyReport:
            guard let key = try? decodePayload(as: SafetyReportPayload.self).reportKey,
                  !key.isEmpty else { return nil }
            return key
        case .progressCursor, .quizSubmit, .notebookWrite, .highlightWrite,
             .notebookDelete, .commitment, .savedToggle, .readingSession,
             .listeningSession, .readingSettings:
            return nil
        }
    }
}
