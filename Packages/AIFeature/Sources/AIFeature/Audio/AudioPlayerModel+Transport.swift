import Foundation

// The four transport controls, relocated verbatim from `AudioPlayerModel.swift`
// (which is at its 600-line budget). They drive the actor and the listening
// accrual only; none of them writes the model's `private(set)` published state.

extension AudioPlayerModel {

    public func togglePlayPause() async {
        guard acceptsSessionWork else { return }
        if isPlaying {
            // Park BEFORE offering: the actor's `.playingChanged(false)` arrives
            // asynchronously, and an unparked accrual would leave the audible
            // tail out of this post.
            await player.pause()
            parkListening()
            postAccruedListening("pause")
        } else {
            // Deliberately no `resumeListening()` here. The actor's
            // `.playingChanged(true)` is the ONLY thing that may start
            // crediting, and it is emitted only when a chapter is actually
            // loaded and queued. Resuming here too meant a tap after a FAILED
            // load started the wall clock against silence, and the deployed
            // route adds every millisecond it is handed
            // (`app/app/api/book/_lib/book-metrics-repo.ts:111`).
            // The session is taken first: after a sleep-timer stop or a chapter
            // end it was given back, and this tap is the listener's word (CL-020).
            await resumePlayback()
        }
    }

    public func seek(to globalTime: Double) async {
        guard acceptsSessionWork else { return }
        observeListening()
        await player.seek(to: globalTime)
    }

    public func skipForward() async {
        guard acceptsSessionWork else { return }
        observeListening()
        await player.skipForward()
    }

    public func skipBackward() async {
        guard acceptsSessionWork else { return }
        observeListening()
        await player.skipBackward()
    }
}
