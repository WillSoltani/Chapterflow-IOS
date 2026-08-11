/// Phase of the audio player presented to the UI.
public enum AudioPlayerPhase: Sendable, Equatable {
    case idle
    case loading
    case ready
    case recovering
    /// The chapter could not be prepared because the device has no usable
    /// connection and no complete download of it exists.
    ///
    /// Distinct from ``error(_:)`` because the remedy is different and the user
    /// can act on it: reconnect, or download the chapter while online. Silence
    /// was the previous answer — `plan` stayed `nil`, the mini-player's own gate
    /// hid it, and a tapped Listen produced nothing at all.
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
            return "You're offline. Downloaded chapters play without a connection."
        case .error(let message):
            return message.isEmpty ? "Audio couldn't be played." : message
        }
    }

    /// SF Symbol paired with ``statusMessage``. Status is never colour-only
    /// (AGENTS §14): the symbol and the text carry it together.
    public var statusSymbolName: String? {
        switch self {
        case .idle, .ready:
            return nil
        case .loading, .recovering:
            return nil
        case .offline:
            return "wifi.slash"
        case .error:
            return "exclamationmark.triangle"
        }
    }
}
