import CoreKit
import Foundation

/// Phase of the audio player presented to the UI.
public enum AudioPlayerPhase: Sendable, Equatable {
    case idle
    case loading
    case ready
    case recovering
    /// The chapter could not be prepared because the device could not reach the
    /// server.
    ///
    /// Distinct from ``error(_:)`` because the remedy is different and the user
    /// can act on it. Silence was the previous answer — `plan` stayed `nil`, the
    /// mini-player's own gate hid it, and a tapped Listen produced nothing at
    /// all, which is the silent failure AGENTS §14 forbids.
    ///
    /// This case is now the UNDETERMINED one: the device could not reach the
    /// server AND the download owner could not say whether the chapter is on
    /// this device. The two cases below are the ones it could answer.
    case offline
    /// Offline, and this chapter is provably not downloaded.
    ///
    /// Separate from ``offline`` because the remedy exists and is different: the
    /// listener can download the book and it will play with no connection at
    /// all (WP-AUDIO-OFFLINE-01). Saying so is only allowed here — where the
    /// download owner was asked and answered.
    case offlineNotDownloaded
    /// Offline, and part of this download is no longer on the device.
    ///
    /// An interrupted transfer, or an eviction that reclaimed some of the book.
    /// Never reported as "not downloaded": telling someone to download a book
    /// they already downloaded hides that something was removed.
    case offlineIncompleteDownload
    /// The server refused narration for this account.
    ///
    /// The plan route answers 403 `pro_required` to anyone whose server-side
    /// plan is not Pro (`audio/route.ts:256-259` at backend `220cc8ae`,
    /// :385-388 at `f6c776d`). `ErrorEnvelope` maps it to the
    /// typed reason (`AppError.ForbiddenReason.proRequired`, V5-19), which is read
    /// as itself. A bare `.forbidden` is still read the same way until the W8
    /// deploy guarantees the code. Every other 403 this route sends is typed and
    /// is not the Pro gate: `account_deleted`, and `book_not_started` or
    /// `chapter_locked` from the chapter-access check the route now runs
    /// (`audio/route.ts:278-286` at backend `220cc8ae`).
    /// It is a statement, not a load failure (invariant 11): the listener is
    /// told narration needs Pro, and no "Try again" re-sends a billable request
    /// the server has already refused.
    case requiresPro
    /// The server's daily cap on new chapter audio (W8-IOS-SERVER-PARITY, V8-03).
    ///
    /// The plan route reserves one unit of a per-reader daily allowance before
    /// it generates narration (20 a UTC day, shared by listening and downloads:
    /// `audio/route.ts:313-322`, `audio-generation-limit-core.ts:8` at backend
    /// `220cc8ae`) and answers 429 `rate_limited` with no `Retry-After` once it is
    /// spent (`_lib/http.ts:443-448`), which `ErrorEnvelope` maps to a daily
    /// ``AppError/RateLimitScope/daily`` limit. The associated value is the
    /// server's own sentence. No retry can clear it before the server's day
    /// rolls over, so no "Try again" is offered; the bar can still be put away.
    case dailyLimitReached(String)
    case error(String)

    /// Whether this phase is a failure the user is being asked to act on.
    public var isFailure: Bool {
        switch self {
        case .offline, .offlineNotDownloaded, .offlineIncompleteDownload, .requiresPro,
             .dailyLimitReached, .error:
            return true
        case .idle, .loading, .ready, .recovering:
            return false
        }
    }

    /// The one-line status the mini-player and Now Playing both show, or `nil`
    /// when the player is simply playing and needs no explanation.
    ///
    /// Kept on the phase rather than in a view so the two surfaces cannot drift
    /// and so a package test can assert the user-visible wording.
    public var statusMessage: String? {
        switch self {
        case .idle, .ready:
            return nil
        case .loading:
            return "Preparing audio…"
        case .recovering:
            return "Reconnecting…"
        case .offline:
            // Still says nothing about downloads, and for an unchanged reason.
            // This case is the one where the download owner could not be asked
            // or could not answer, so nothing here knows whether this chapter is
            // on the device: a message promising that downloads play offline
            // would be a claim this path never established, and one telling the
            // listener to download the book might be telling them to fetch what
            // they already have. The two cases that DID establish it say so
            // below.
            return "You're offline. Audio needs a connection."
        case .offlineNotDownloaded:
            return "You're offline. Download this book to listen without a connection."
        case .offlineIncompleteDownload:
            return "Part of this download is missing. Download the book again to listen offline."
        case .requiresPro:
            return "Listening to chapters is part of ChapterFlow Pro."
        case .dailyLimitReached(let message):
            // The server's words; CoreKit's own daily-limit sentence when it sent none.
            return message.isEmpty
                ? AppError.rateLimited(retryAfter: nil, scope: .daily).errorDescription
                : message
        case .error(let message):
            return message.isEmpty ? "Audio couldn't be played." : message
        }
    }

    /// SF Symbol paired with ``statusMessage``. Status is never colour-only
    /// (AGENTS §14): the symbol and the text carry it together.
    public var statusSymbolName: String? {
        switch self {
        case .idle, .ready, .loading, .recovering:
            return nil
        case .offline, .offlineNotDownloaded:
            return "wifi.slash"
        case .offlineIncompleteDownload, .error:
            return "exclamationmark.triangle"
        case .requiresPro:
            return "lock.fill"
        case .dailyLimitReached:
            return "clock"
        }
    }

    // MARK: - Classification

    /// The phase a load failure is shown as.
    ///
    /// Connectivity gets its own case because its remedy is different and the
    /// user can act on it. Everything else keeps the underlying description
    /// rather than being flattened into a generic apology — a decode failure and
    /// a missing chapter are not the same problem, and hiding which one happened
    /// is how a bug becomes unreportable.
    public static func forFailure(_ error: Error) -> AudioPlayerPhase {
        // A chapter load carries what the download owner said BEFORE it went to
        // the network (WP-AUDIO-OFFLINE-01), which is the only thing that can
        // turn "you're offline" into an instruction the listener can act on.
        if let load = error as? AudioChapterLoadFailure {
            guard isConnectivityFailure(load.underlying) else {
                return forFailure(load.underlying)
            }
            switch load.absence {
            case .notDownloaded: return .offlineNotDownloaded
            case .incomplete: return .offlineIncompleteDownload
            // Defensive identity. `loadChapter` never wraps an undetermined
            // absence — it rethrows the error bare, which lands on the same
            // answer one line below — so this arm exists to keep the mapping
            // total rather than to be produced.
            case .undetermined: return .offline
            }
        }
        if isConnectivityFailure(error) { return .offline }
        // The plan route's Pro gate (see ``requiresPro``): the typed reason, or
        // a bare `.forbidden` until the W8 deploy. Matched with a `default` arm
        // so an `AppError` case another package adds compiles.
        if let appError = error as? AppError {
            // Only the DAILY cap (see ``dailyLimitReached``); a burst 429 with
            // `Retry-After` stays an error a retry can clear.
            if appError.isDailyLimit { return .dailyLimitReached(appError.localizedDescription) }
            if appError.forbiddenReason == .proRequired { return .requiresPro }
            switch appError {
            case .forbidden: return .requiresPro
            default: break
            }
        }
        return .error(error.localizedDescription)
    }

    /// Whether this error means "the device could not reach the server", as
    /// opposed to "the server answered and said no".
    ///
    /// Deliberately conservative: an unrecognised error is NOT called offline,
    /// because telling a user to check their connection when the real fault is
    /// a rejected chapter sends them to fix something that is not broken.
    public static func isConnectivityFailure(_ error: Error) -> Bool {
        if let appError = error as? AppError {
            // Only `.offline` is connectivity; every other case — including any
            // a later package adds — is the server (or the app) saying no.
            switch appError {
            case .offline:
                return true
            default:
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
}
