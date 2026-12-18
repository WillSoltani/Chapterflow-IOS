import Foundation
import Models

// MARK: - Sleep timer
//
// Relocated from `AudioPlayer.swift` (which is at its 600-line budget) with
// behaviour unchanged. It is the natural neighbour of the only other reader of
// `sleepTimerOption` — the chapter boundary in
// `AudioPlayer+RepositoryWork.handleChapterEnd`, which consults it instead of
// auto-advancing — and it touches nothing this actor keeps private: the timer
// handle, the chosen option, the session guard and `pause()`.

extension AudioPlayer {

    public func setSleepTimer(_ option: SleepTimerOption) {
        guard acceptsSessionWork else { return }
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        // Recorded even for `.off`, because the chapter boundary reads it.
        sleepTimerOption = option
        guard option != .off else { return }

        switch option {
        case .off:
            break
        case .endOfChapter:
            // No timer to schedule: this option is a rule the chapter boundary
            // applies (`handleChapterEnd` stops instead of auto-advancing).
            // It used to fall through to nothing at all, which made the control
            // decorative — the listener chose "stop at the end of this chapter"
            // and the app played on.
            break
        case .minutes(let m):
            sleepTimerTask = Task {
                try? await Task.sleep(for: .seconds(Double(m) * 60))
                if !Task.isCancelled {
                    self.sleepTimerFired()
                }
            }
        }
    }

    /// The minutes timer ran out. Internal so the host lane can fire it
    /// without waiting minutes for it.
    func sleepTimerFired() {
        endPlaybackWithNothingQueued()
    }

    /// Stops at this actor's own word with nothing it will start by itself: the
    /// chapter ended with no auto-advance, "End of chapter" was chosen, or the
    /// minutes timer fired.
    ///
    /// `.playbackEnded` follows the `.playingChanged(false)` that `pause()`
    /// announces. It is what tells ``AudioPlayerModel`` it may give the audio
    /// session back, so the music the listener was playing before they pressed
    /// Listen can resume (CL-020). A listener's own pause is NOT this: they can
    /// resume from the lock screen, which needs the session.
    func endPlaybackWithNothingQueued() {
        guard acceptsSessionWork else { return }
        pause()
        emit(.playbackEnded)
    }
}
