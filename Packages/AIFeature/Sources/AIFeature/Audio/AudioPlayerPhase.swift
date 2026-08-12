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
    case offline
    case error(String)

    /// Whether this phase is a failure the user is being asked to act on.
    public var isFailure: Bool {
        switch self {
        case .offline, .error: return true
        case .idle, .loading, .ready, .recovering: return false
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
            // Deliberately says nothing about downloads. Audio narration is
            // fetched per chapter and this app cannot yet play a chapter's audio
            // without a connection (see the drift ledger entry audio-plan.get
            // [offline_playback]), so promising otherwise would send a listener
            // out of range on a claim the device cannot keep.
            return "You're offline. Audio needs a connection."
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
        case .offline:
            return "wifi.slash"
        case .error:
            return "exclamationmark.triangle"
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
        isConnectivityFailure(error) ? .offline : .error(error.localizedDescription)
    }

    /// Whether this error means "the device could not reach the server", as
    /// opposed to "the server answered and said no".
    ///
    /// Deliberately conservative: an unrecognised error is NOT called offline,
    /// because telling a user to check their connection when the real fault is
    /// a rejected chapter sends them to fix something that is not broken.
    public static func isConnectivityFailure(_ error: Error) -> Bool {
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
}
