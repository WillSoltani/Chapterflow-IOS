import CoreKit
import Foundation

// WP-AUDIO-02 — offline listening, and the failure that used to be silent.
//
// Two things were wrong at once. `AudioPlayer.loadChapter` always went to the
// network, so a chapter whose audio was already on the device still could not
// start with the radio off; and when that fetch failed, `plan` stayed nil, the
// mini-player's own gate hid the bar, and a tapped Listen produced NOTHING —
// no message, no retry, no explanation. The first half is fixed in the actor
// (a complete download is preferred over a fetch). This file owns the second:
// naming the failure, and giving the user something to do about it.

@MainActor
extension AudioPlayerModel {

    /// Classifies a load failure into the phase the user is shown.
    ///
    /// Connectivity gets its own phase because its remedy is different and the
    /// user can act on it. Everything else keeps the underlying description
    /// rather than being flattened into a generic apology — a decode failure and
    /// a missing chapter are not the same problem, and hiding which one happened
    /// is how a bug becomes unreportable.
    static func failurePhase(for error: Error) -> AudioPlayerPhase {
        if isConnectivityFailure(error) { return .offline }
        return .error(error.localizedDescription)
    }

    /// Whether this error means "the device could not reach the server", as
    /// opposed to "the server answered and said no".
    ///
    /// Deliberately conservative: an unrecognised error is NOT called offline,
    /// because telling a user to check their connection when the real fault is
    /// a rejected chapter sends them to fix something that is not broken.
    static func isConnectivityFailure(_ error: Error) -> Bool {
        if let appError = error as? AppError {
            switch appError {
            case .offline:
                return true
            case .unauthenticated, .reauthRequired, .verifierUnavailable,
                 .rateLimited, .forbidden, .invalidInput, .notFound,
                 .server, .decoding:
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost,
                 .dataNotAllowed, .cannotConnectToHost, .cannotFindHost,
                 .timedOut, .internationalRoamingOff, .secureConnectionFailed:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// Replays the last chapter this model was asked to play.
    ///
    /// This is what makes the failure states actionable rather than terminal.
    /// It is a no-op when nothing has been requested, and it goes through
    /// ``play(bookId:chapterNumber:offlineDirectory:startAt:)`` unchanged, so a
    /// retry re-parks the accrual, re-checks the download, and re-honours the
    /// session boundary exactly as the first attempt did — a retry must not
    /// become a second, subtly different entry point.
    public func retryLastPlay() async {
        guard acceptsSessionWork, let request = lastPlayRequest else { return }
        await play(
            bookId: request.bookId,
            chapterNumber: request.chapterNumber,
            offlineDirectory: request.offlineDirectory,
            startAt: request.startAt
        )
    }

    /// Whether there is a request a retry could replay. Drives whether the
    /// failure surfaces offer a "Try again" control at all: a button that
    /// provably cannot do anything is worse than no button (AGENTS §3).
    public var canRetryPlayback: Bool { lastPlayRequest != nil }
}
