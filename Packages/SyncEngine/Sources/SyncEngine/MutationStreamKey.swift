import Foundation
import Persistence

// MARK: - Causal stream key
//
// A *causal stream* is the unit within which durable mutations must preserve
// order: `account identity + entity scope`. Two mutations in the same stream are
// causally dependent (a later cursor supersedes an earlier one; a delete depends
// on its create), so an earlier non-applied mutation MUST block later ones in the
// same stream. Mutations in *different* streams are independent and proceed.
//
// The entity scope is derived from the decoded payload:
//   - book-scoped kinds (cursor, saved, reading session, commitment-create) → `book:<bookId>`
//   - commitment-update → `commitment:<commitmentId>`
//   - annotation kinds (notebook/highlight write, notebook delete) → `annotation:<localId>`
//     (falling back to `entry:<serverEntryId>`, then `book:<bookId>`)
//   - review grade → `card:<cardId>`
//   - quiz submit → `quiz:<bookId>:<chapterNumber>`
//   - reading settings → `settings` (account-wide, last-write-wins)
//
// When the payload cannot be decoded or a kind is unknown, the mutation gets a
// unique singleton stream keyed by its mutation id: it neither blocks nor is
// blocked by any other row (it is quarantined on dispatch anyway), so an
// unreadable row can never stall unrelated causal streams.

extension SyncMutationSnapshot {

    /// The causal-stream key: `userId + "|" + entityScope`.
    ///
    /// Deterministic and side-effect free. Never throws — an undecodable payload
    /// yields a per-row singleton scope so it cannot block unrelated work.
    var streamKey: String {
        "\(userId)|\(entityScope)"
    }

    private var entityScope: String {
        guard let kind else { return singletonScope }
        do {
            switch kind {
            case .progressCursor:
                return "book:\(try decodePayload(as: ProgressCursorPayload.self).bookId)"
            case .savedToggle:
                return "book:\(try decodePayload(as: SavedTogglePayload.self).bookId)"
            case .readingSession:
                return "book:\(try decodePayload(as: ReadingSessionPayload.self).bookId)"
            case .listeningSession:
                // Deliberately NOT the `book:` stream. A listening increment is
                // additive and commutative: it depends on no cursor, no saved
                // state, and no other increment, so nothing is made correct by
                // ordering it behind them — while sharing their stream would let
                // one increment the server keeps refusing stall that book's
                // cursor and saved-state writes until the retry ceiling. Rows in
                // this stream still drain in `createdAt` order among themselves.
                return "audio:\(try decodePayload(as: ListeningSessionPayload.self).bookId)"
            case .commitment:
                let payload = try decodePayload(as: CommitmentPayload.self)
                if let commitmentId = payload.commitmentId, !commitmentId.isEmpty {
                    return "commitment:\(commitmentId)"
                }
                return "book:\(payload.bookId)"
            case .reviewGrade:
                return "card:\(try decodePayload(as: ReviewGradePayload.self).cardId)"
            case .notebookWrite:
                return annotationScope(try decodePayload(as: NotebookWritePayload.self).streamAnchor)
            case .highlightWrite:
                return annotationScope(try decodePayload(as: HighlightWritePayload.self).streamAnchor)
            case .notebookDelete:
                let payload = try decodePayload(as: NotebookDeletePayload.self)
                return annotationScope(
                    .init(localAnnotationId: payload.localAnnotationId,
                          entryId: payload.serverEntryId,
                          bookId: nil)
                )
            case .quizSubmit:
                let payload = try decodePayload(as: QuizSubmitPayload.self)
                return "quiz:\(payload.bookId):\(payload.chapterNumber)"
            case .readingSettings:
                // Account-wide settings scope: every reading-settings write for one
                // account shares a single causal stream, so a stalled earlier PATCH
                // blocks later ones and last-write-wins ordering is preserved.
                return "settings"
            case .safetyBlock:
                // Per-PERSON, and deliberately not per-direction: block and unblock
                // of the same person are causally dependent, so an unblock must
                // never overtake the block it lifts. Blocks of DIFFERENT people are
                // independent, so one target the server keeps refusing cannot stall
                // the rest of the user's safety work.
                return "safety-block:\(try decodePayload(as: SafetyBlockPayload.self).userId)"
            case .safetyReport:
                // Each report is independent: one refused report must never hold
                // back the next one the user files.
                return "safety-report:\(try decodePayload(as: SafetyReportPayload.self).reportKey)"
            }
        } catch {
            return singletonScope
        }
    }

    private func annotationScope(_ anchor: AnnotationStreamAnchor) -> String {
        if let local = anchor.localAnnotationId, !local.isEmpty {
            return "annotation:\(local)"
        }
        if let entry = anchor.entryId, !entry.isEmpty {
            return "entry:\(entry)"
        }
        if let book = anchor.bookId, !book.isEmpty {
            return "book:\(book)"
        }
        return singletonScope
    }

    /// A per-row scope so unreadable / unknown rows never block real streams.
    private var singletonScope: String { "mutation:\(mutationId)" }
}

// MARK: - Annotation stream anchoring

/// The fields an annotation-shaped payload can contribute to a causal stream key.
struct AnnotationStreamAnchor {
    let localAnnotationId: String?
    let entryId: String?
    let bookId: String?
}

extension NotebookWritePayload {
    var streamAnchor: AnnotationStreamAnchor {
        AnnotationStreamAnchor(localAnnotationId: localAnnotationId, entryId: entryId, bookId: bookId)
    }
}

extension HighlightWritePayload {
    var streamAnchor: AnnotationStreamAnchor {
        AnnotationStreamAnchor(localAnnotationId: localAnnotationId, entryId: entryId, bookId: bookId)
    }
}
