import Foundation

// MARK: - When the audio session is taken, and when it is given back (CL-020)
//
// A `.playback` session is not mixable: activating it silences whatever the
// listener was playing in another app. So it is taken on the listener's word and
// on nothing else — the first accepted play — and handed back, with
// `.notifyOthersOnDeactivation` so their music can resume, as soon as this
// player has nothing left to play. It used to be activated when the account
// scope opened (`AudioPlayerModel.init`) and again on every session-boundary
// resume, so launching the app stopped the listener's podcast before they had
// touched anything, and a failure to set it up was swallowed under a comment
// that called it harmless.
//
// The rules live here, against ``AudioSessionControlling``, so the host
// `swift test` lane executes every one of them (`AudioSessionActivationTests`,
// `AudioSessionInterruptionTests`); `SystemAudioSessionController` only forwards
// them to `AVAudioSession`.

extension AudioPlayerModel {

    /// What a listener is told when the session could not be taken. It names
    /// the likely cause and the remedy, because the failure bar offers "Try
    /// again" and the retry only helps once the other audio has stopped.
    static let audioSessionUnavailableMessage =
        "Audio couldn't start because another app is using the speaker. Stop the other audio, then try again."

    /// Takes the session for spoken-audio playback.
    ///
    /// Called before anything this model starts can be heard. A failure is
    /// never swallowed: it ends playback in a failure phase with actionable
    /// text, and because it happens before the actor is asked to play, the
    /// listening accrual is never started.
    ///
    /// - Returns: whether playback may go ahead.
    func activateAudioSession() async -> Bool {
        do {
            try audioSession.setSpokenAudioPlaybackCategory()
            try audioSession.activate()
        } catch {
            // A chapter change while the previous chapter plays re-activates an
            // already active session; if even that fails, nothing may go on
            // playing under a failure phase that claims it stopped.
            if isPlaying { await player.pause() }
            endPlayback(in: .error(Self.audioSessionUnavailableMessage))
            return false
        }
        isAudioSessionActive = true
        return true
    }

    /// Gives the session back, telling the audio the listener was playing
    /// before that it may resume. A no-op when this player never took it.
    func deactivateAudioSession() {
        guard isAudioSessionActive else { return }
        isAudioSessionActive = false
        // Deactivation can only fail while I/O is still running, and every
        // caller stops the transport first. There is nothing a listener could
        // do about it, so it is not surfaced — but the flag is cleared either
        // way, so the next play re-takes the session from scratch.
        try? audioSession.deactivateNotifyingOthers()
    }

    /// Plays whatever the actor has queued, at the listener's request (the
    /// mini-player and Now Playing play buttons, the lock screen's play
    /// command). The session is taken first, so the first sample is never
    /// played into a session this app does not hold.
    ///
    /// A tap with nothing queued (no chapter loaded, or a queue a chapter end
    /// drained) takes nothing: silencing the listener's other audio for a play
    /// the actor is going to refuse is the defect this file exists to remove.
    /// If the actor refuses anyway (a race), the session is given straight back.
    func resumePlayback() async {
        guard acceptsSessionWork, await player.hasPlayableQueue else { return }
        guard await activateAudioSession() else { return }
        guard acceptsSessionWork else { return }
        if await player.play() == false { deactivateAudioSession() }
    }

    // MARK: - Interruptions, route changes, media-services reset (CL-085)

    /// Subscribes to the controller's events for as long as this scope lives.
    /// The task is `interruptionTask`, which both session-boundary paths cancel.
    func observeAudioSessionEvents() {
        let events = audioSession.events()
        interruptionTask = Task { [weak self] in
            for await event in events {
                guard let self, self.acceptsSessionWork else { break }
                await self.handleAudioSessionEvent(event)
            }
        }
    }

    /// Applies one session event. Internal so the host lane can drive it
    /// directly as well as through a controller's stream.
    func handleAudioSessionEvent(_ event: AudioSessionEvent) async {
        guard acceptsSessionWork else { return }
        switch event {
        case .interruptionBegan:
            // A call must not be billed as listening. The actor's pause emits
            // `.playingChanged(false)`, which parks the accrual — but that
            // arrives through a stream, so the clock is parked here too, at the
            // instant the interruption began.
            resumesAfterInterruption = isPlaying
            await player.pause()
            parkListening()

        case .interruptionEnded(let shouldResume):
            // Resumed only when the system advises it AND this player was
            // playing when the interruption began: a listener who had paused
            // before their phone rang did not ask for audio afterwards.
            let resume = shouldResume && resumesAfterInterruption
            resumesAfterInterruption = false
            guard resume else { return }
            // Reactivated FIRST: the interruption deactivated the session, and
            // a play into an inactive session is silence the model would
            // otherwise count as playback.
            await resumePlayback()

        case .routeChanged(.oldDeviceUnavailable):
            // Headphones unplugged: continuing out loud is not what the
            // listener asked for.
            await player.pause()
            parkListening()

        case .routeChanged(.other):
            break

        case .mediaServicesReset:
            // Every audio object is invalid, so anything claiming to play is a
            // lie and time measured against it would be invented. Stop, rebuild
            // the queue from fresh items at the same place, and forget the
            // session: the next play re-sets the category and re-activates,
            // which is what makes that tap work.
            resumesAfterInterruption = false
            parkListening()
            await player.rebuildAfterMediaServicesReset()
            isAudioSessionActive = false
        }
    }
}

// MARK: - Transport controls
//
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
