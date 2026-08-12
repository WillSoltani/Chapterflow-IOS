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
    /// Today that is `reviewGrade` alone: the reviews deck must know that a card
    /// it can still see was already answered, because the schedule it would show
    /// is server truth this device has not read back yet. Every other kind's
    /// owner reconciles from its own authoritative read (a book state, a notebook
    /// listing) and needs nothing from here.
    var acknowledgementSubject: String? {
        guard let kind else { return nil }
        switch kind {
        case .reviewGrade:
            guard let cardId = try? decodePayload(as: ReviewGradePayload.self).cardId,
                  !cardId.isEmpty else { return nil }
            return cardId
        case .progressCursor, .quizSubmit, .notebookWrite, .highlightWrite,
             .notebookDelete, .commitment, .savedToggle, .readingSession,
             .listeningSession, .readingSettings:
            // `listeningSession` is deliberately here rather than above: audio
            // listening time is reconciled by its own authoritative read, so
            // nothing keys on a settled outcome for it.
            return nil
        }
    }
}
