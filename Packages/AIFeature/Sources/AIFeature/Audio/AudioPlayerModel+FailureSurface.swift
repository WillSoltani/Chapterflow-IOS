import Foundation

// MARK: - What the failure bar asks, and the retry it offers
//
// Relocated from `AudioPlayerModel.swift` (which is at its 600-line budget).
// One subject: a Listen that did not work must be VISIBLE, actionable and
// leavable (AGENTS §14, §3) — so the bar shows at all, offers "Try again" only
// when a retry could really do something, and offers its X only when putting
// the bar away cannot hide audio that is still playing.
//
// `dismissPlaybackFailure()` deliberately stayed behind: it is the only member
// of this surface that WRITES `phase` and `plan`, whose setters are
// `private(set)` and reachable only from the file that declares them.
extension AudioPlayerModel {

    /// Whether this model's mini-player bar should be shown above the tab bar.
    ///
    /// Deliberately NOT gated on a loaded plan any more: `plan` is nil for every
    /// load that has not succeeded yet, so the old gate made a failed Listen
    /// produce nothing at all — no bar, no message, no way to retry, the silent
    /// failure AGENTS §14 forbids. `.idle` means nothing was asked for.
    public var showMiniPlayer: Bool { phase != .idle }

    /// Replays the last chapter this model was asked to play.
    ///
    /// This is what makes a failure actionable rather than terminal. It is a
    /// no-op when nothing has been requested, and goes through `play(bookId:…)`
    /// unchanged, so a retry re-parks the accrual, re-honours the session
    /// boundary, and credits nothing unless the actor accepts the play — exactly
    /// as the first attempt did.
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
    /// failure surfaces offer "Try again" at all: a button that provably cannot
    /// do anything is worse than no button (AGENTS §3).
    /// Never after ``AudioPlayerPhase/requiresPro``: the server refused the
    /// account, and a retry would only re-send a billable request it refuses.
    /// Never after ``AudioPlayerPhase/dailyLimitReached(_:)`` either: nothing
    /// clears the server's daily cap before its day rolls over (V8-03).
    public var canRetryPlayback: Bool {
        guard lastPlayRequest != nil else { return false }
        switch phase {
        case .requiresPro, .dailyLimitReached:
            return false
        case .idle, .loading, .ready, .recovering, .offline, .offlineNotDownloaded,
             .offlineIncompleteDownload, .error:
            return true
        }
    }

    /// Where the audio in the queue is coming from (WP-AUDIO-OFFLINE-01).
    ///
    /// DERIVED from the plan that is actually loaded, not tracked beside it: the
    /// player builds its queue from exactly these URLs, so a badge computed this
    /// way cannot claim a download while remote segments play, and there is no
    /// second value to leave stale at a chapter boundary or a recovery.
    ///
    /// An empty or absent plan is `.streaming` — the unremarkable case, which
    /// says nothing on screen — because a chapter with no segments has not been
    /// shown to be on this device.
    public var playbackSource: AudioPlaybackSource {
        guard let plan, !plan.segments.isEmpty else { return .streaming }
        return plan.segments.allSatisfy { $0.url.isFileURL } ? .download : .streaming
    }

    /// Whether the failure bar may be put away — and the single source of truth
    /// the bar's X button and ``dismissPlaybackFailure()`` both key on.
    ///
    /// A load can fail while the PREVIOUS chapter is still playing: nothing
    /// pauses or clears the queue before the fetch. Dismissing there hid a bar
    /// over audible audio — the mini-player is gated on `phase != .idle`, so the
    /// whole bar vanished and the lock screen was cleared with it while the
    /// chapter played on with no control anywhere in the app. While audio plays
    /// the bar keeps a working play/pause instead; pausing makes it dismissable.
    public var canDismissPlaybackFailure: Bool { phase.isFailure && !isPlaying }
}
