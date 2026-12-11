import CoreKit
import Foundation

// MARK: - What a refused narration plan means for the rest of a run (V8-03)
//
// A whole-book download asks the plan route (`GET …/audio?mode=plan`, billable)
// once per chapter, BEFORE any segment moves. Read at backend `220cc8ae` and in
// production `e8ed5bbd6`, that route refuses a chapter in five ways
// (`books/[bookId]/chapters/[chapterNumber]/audio/route.ts`):
//   - 403 `pro_required` (:256-259): the account's plan has no narration;
//   - 403 `book_not_started` / `chapter_locked` (:278-286): the chapter-access check;
//   - 404 `no_audio` (:307-310, and `_lib/audio-narration-core.ts:779`): the chapter
//     has no narration to give;
//   - 429 `rate_limited` (:313-322, :454; `_lib/http.ts:443-448`): the reader's daily
//     allowance of new chapter audio — 20 a UTC day (`audio-generation-limit-core.ts:8`),
//     SHARED with listening — is spent;
//   - 503 `tts_unavailable` (`audio-narration-core.ts:732, :751`): not ready yet.
// Before this package every answer but the 403 failed the whole run and kept no
// clip. Text and quizzes are now finished whatever narration answers; only what
// the refusal says about narration changes.

/// How the audio phase reads one refused plan request.
enum DownloadPlanRefusal: Sendable, Equatable {
    /// 403 `pro_required`, or a bare 403 read the same way until the W8 deploy
    /// guarantees the code. Narration is not this account's: no further plan
    /// request this run, and nothing is left pending (the base behaviour).
    case narrationNotIncluded
    /// Any 429. No further plan request this run — the next would be refused
    /// too, and each one asked is a unit of the shared daily allowance — and
    /// narration is left pending.
    case dailyCap
    /// 404: the chapter has no narration. Remembered for the chapter (a marker
    /// file beside its plan record), never asked again, and not pending.
    case noAudio
    /// 503 `tts_unavailable` or any other 5xx: this chapter is skipped for this
    /// run, the next chapter is still asked for, and narration is left pending.
    case notReady

    /// The refusal `error` is, or `nil` when the run must rethrow it as before:
    /// cancellation, a transport failure (`.offline`, a `URLError`), a decoding
    /// failure, every typed 403 but `pro_required` (`chapter_locked`,
    /// `book_not_started`, …), a 400, 401 or 402, and the client-side
    /// ``AppError/localAuthUnavailable`` (no request was sent, the server said
    /// nothing). The Wi-Fi-only refusal is thrown before the request is sent.
    static func classify(_ error: Error) -> DownloadPlanRefusal? {
        guard let appError = error as? AppError else { return nil }
        switch appError {
        case .forbidden:
            return .narrationNotIncluded
        case .rateLimited:
            return .dailyCap
        case .notFound:
            // `ErrorEnvelope` maps every 404 to `.notFound` without its code. The
            // plan route's other 404, `book_not_found` (:275), cannot reach this
            // phase: the manifest request for the same book answered first.
            return .noAudio
        case .verifierUnavailable:
            // A 503 (`verifier_unavailable`), like any other 5xx below.
            return .notReady
        case .server(_, _, _, let refusal):
            if appError.forbiddenReason == .proRequired { return .narrationNotIncluded }
            // `ErrorEnvelope`'s default arm: the plan route sends no status into
            // it but a 5xx (`throttled` is a 503 the client already retried).
            guard refusal == nil, !appError.isLocalAuthUnavailable else { return nil }
            return .notReady
        case .unauthenticated, .reauthRequired, .offline, .invalidInput, .decoding:
            return nil
        }
    }
}

/// What one run learned about its narration, folded from the refusals it met.
struct DownloadNarrationTally: Sendable, Equatable {
    /// No further plan request may be sent this run.
    private(set) var stopsAsking = false
    private var heldBack = false
    private var notIncluded = false

    mutating func record(_ refusal: DownloadPlanRefusal) {
        switch refusal {
        case .narrationNotIncluded:
            stopsAsking = true
            notIncluded = true
        case .dailyCap:
            stopsAsking = true
            heldBack = true
        case .noAudio:
            break
        case .notReady:
            heldBack = true
        }
    }

    /// Whether the finished download should say some narration is still to
    /// come. Never after a refusal of narration itself: Update could only be
    /// refused again.
    var narrationPending: Bool { heldBack && !notIncluded }
}

/// The value the download record's `errorMessage` column carries on a
/// DOWNLOADED record whose narration is still to come (no schema change).
///
/// Only ``BackgroundStore/markDownloadComplete(bookId:userId:narrationPending:)``
/// writes it, together with status `.downloaded`; every write that leaves that
/// status also replaces the column (`upsertBookDownload` and
/// `markDownloadStopped` with `nil`, `markDownloadFailed` with its reason, the
/// integrity check in `reconcile` with the missing-files sentence). The one
/// reader, `reconcile`, turns it into ``VerifiedDownload/narrationPending`` and
/// hands a downloaded record's snapshot no message at all, so no surface that
/// draws a failure's message can ever be given it. Compared against this
/// constant, never against `nil`.
enum DownloadNarrationPending {
    static let marker = "cf.download.narration-pending.v1"
}

// MARK: - What the Downloads list may say about narration

extension VerifiedDownload {

    /// ``DownloadedBookInfo/includesNarration`` for this record: `nil` (the list
    /// says nothing) while narration is still to come and none is stored yet,
    /// because "Text only, no narration" would claim the opposite of what the
    /// server said (V8-03). Otherwise, for a finished download, whether any
    /// narration is stored.
    var listedNarration: Bool? {
        guard status == .downloaded, !(narrationPending && audioSegmentCount == 0) else { return nil }
        return audioSegmentCount > 0
    }
}
