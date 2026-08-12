@preconcurrency import AVFoundation
import MediaPlayer
import Models
import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

@MainActor
extension AudioPlayerModel {
    func setupAudioSession() {
        #if canImport(UIKit)
        do {
            try AVAudioSession.sharedInstance().setCategory(
                .playback,
                mode: .spokenAudio,
                options: []
            )
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Non-fatal: audio still works without background-session optimization.
        }
        #endif
    }

    // MARK: - Interruption, route, media-services reset, backgrounding
    //
    // Every registration below is balanced: each loop is owned by exactly one
    // retained task, and both boundary paths in `AudioPlayerModel` cancel and
    // clear all four before the model is released (AMEND-AUDIO-02: the PR #105
    // class of defect is an observer that outlives its owner). Nothing here
    // crosses an isolation boundary with a non-`Sendable` value: the loops run
    // on the main actor and read only the notification's scalar user-info keys.

    func setupInterruptionObservers() {
        #if canImport(UIKit)
        // Interruptions (phone calls etc.)
        interruptionTask = Task { [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.interruptionNotification
            ) {
                guard let self, self.acceptsSessionWork else { break }
                guard let info = notification.userInfo,
                      let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeValue)
                else { continue }

                if type == .began {
                    // The actor's `pause()` emits `.playingChanged(false)`, which
                    // is what parks the accrual — a call must not be billed as
                    // listening.
                    await self.player.pause()
                } else if type == .ended {
                    let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let opts = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    if opts.contains(.shouldResume) {
                        // Reactivate the session first: after an interruption the
                        // category is still ours but the session is inactive, and
                        // `play()` into an inactive session is silence the model
                        // would otherwise count as playback.
                        self.setupAudioSession()
                        await self.player.play()
                    }
                }
            }
        }

        // Route changes (headphones unplugged → pause)
        routeChangeTask = Task { [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.routeChangeNotification
            ) {
                guard let self, self.acceptsSessionWork else { break }
                guard let info = notification.userInfo,
                      let reasonValue = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue)
                else { continue }

                if reason == .oldDeviceUnavailable {
                    await self.player.pause()
                }
            }
        }

        // Media services were reset: every audio object is invalid. Anything
        // that claims to be playing after this is a lie, and time measured
        // against it would be invented — so stop, tell the truth, and rebuild
        // the session so the user's next tap works.
        mediaResetTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: AVAudioSession.mediaServicesWereResetNotification
            ) {
                guard let self, self.acceptsSessionWork else { break }
                await self.player.pause()
                self.setupAudioSession()
            }
        }

        // Every lifecycle transition after which this process may not run again.
        // Playback CONTINUES across them (this is background audio), so the
        // accrual keeps measuring — but whatever is measured and unaccepted is
        // made durable at each one. Claimed intervals leave the accrual, so the
        // live path can never send them again and the flush is safe to repeat.
        //
        // Three names, not one. `didEnterBackground` alone missed the ordinary
        // way a listener kills an app: opening the app switcher fires only
        // `willResignActive`, and the swipe that follows can terminate the
        // process from there. `willTerminate` is the last call an app that does
        // get it receives. None of the three covers a foreground kill with no
        // transition at all (jetsam, a crash) — that hole is closed on the other
        // side, by `postAccruedListening` recording every unaccepted interval
        // durably within its own reporting window.
        for name in [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willResignActiveNotification,
            UIApplication.willTerminateNotification
        ] {
            lifecycleFlushTasks.append(
                Task { [weak self] in
                    for await _ in NotificationCenter.default.notifications(named: name) {
                        guard let self, self.acceptsSessionWork else { break }
                        await self.persistUnpostedListening()
                    }
                }
            )
        }
        #endif
    }

    // MARK: - MPNowPlayingInfoCenter
    //
    // Lock-screen / Control Center metadata. Relocated here from
    // `AudioPlayerModel.swift` so the producer file keeps room for the
    // listening-time accounting it owns; nothing below measures or posts time.
    //
    // These are the app's THIRD playback surface, next to the mini-player and the
    // accrual, and they are under the same rule as the other two: what they state
    // has to be what the transport is doing. The lock screen and Control Center
    // are also the only surface a listener can see with the app closed, so a
    // stale claim there is the one they cannot check against anything.

    /// The rate the lock screen is allowed to state.
    ///
    /// `MPNowPlayingInfoPropertyPlaybackRate` is not a speed setting: the system
    /// reads a non-zero value as "audio is coming out of the device right now",
    /// draws the pause glyph and runs the elapsed-time counter forward from it.
    /// So the listener's chosen speed may only be published while playback is
    /// actually running; otherwise the honest value is 0.
    private var statedNowPlayingRate: Double { isPlaying ? Double(rate) : 0 }

    func updateNowPlaying(
        plan: AudioNarrationPlan,
        time: Double,
        timeline: AudioTimeline
    ) {
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = plan.chapterTitle ?? "Chapter \(plan.chapterNumber)"
        info[MPMediaItemPropertyAlbumTitle] = plan.bookTitle ?? ""
        info[MPMediaItemPropertyPlaybackDuration] = timeline.totalDuration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        // Reconciled, not assumed. This writes a WHOLE new dictionary, so it is
        // also where a stale claim is minted: it used to publish `Double(rate)`
        // unconditionally, i.e. "playing", for every `.planLoaded` — and a
        // recovery that ends PAUSED settles on exactly that. The listener was
        // paused when the presigned URL expired (or paused while "Reconnecting…"
        // was up), the actor reconciles the transport to that standing
        // instruction and therefore announces nothing more, and the last word the
        // lock screen had was this dictionary claiming rate 1.0 over silence —
        // with a pause glyph to tap and a counter ticking through a chapter
        // nobody was hearing. `resumeAfterSessionBoundary` reached the same lie
        // by the other door: it repaints from here and only THEN decides whether
        // to resume.
        info[MPNowPlayingInfoPropertyPlaybackRate] = statedNowPlayingRate

        #if canImport(UIKit)
        if let artwork = makeArtworkImage(emoji: plan.coverEmoji, colorHex: plan.coverColor) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
                boundsSize: CGSize(width: 600, height: 600)
            ) { _ in artwork }
        }
        #endif

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func updateNowPlayingTime(_ time: Double) {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func updateNowPlayingPlayingState(_ playing: Bool) {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? Double(rate) : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - MPRemoteCommandCenter

    func setupRemoteCommands() {
        guard acceptsSessionWork, remoteCommandTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()

        let playTarget = center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsSessionWork else { return }
                await self.player.play()
            }
            return .success
        }
        remoteCommandTargets.append((center.playCommand, playTarget))

        let pauseTarget = center.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsSessionWork else { return }
                await self.player.pause()
            }
            return .success
        }
        remoteCommandTargets.append((center.pauseCommand, pauseTarget))

        let toggleTarget = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsSessionWork else { return }
                await self.togglePlayPause()
            }
            return .success
        }
        remoteCommandTargets.append((center.togglePlayPauseCommand, toggleTarget))

        center.skipForwardCommand.preferredIntervals = [15]
        let skipForwardTarget = center.skipForwardCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsSessionWork else { return }
                await self.skipForward()
            }
            return .success
        }
        remoteCommandTargets.append((center.skipForwardCommand, skipForwardTarget))

        center.skipBackwardCommand.preferredIntervals = [15]
        let skipBackwardTarget = center.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsSessionWork else { return }
                await self.skipBackward()
            }
            return .success
        }
        remoteCommandTargets.append((center.skipBackwardCommand, skipBackwardTarget))

        let positionTarget = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let e = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsSessionWork else { return }
                await self.seek(to: e.positionTime)
            }
            return .success
        }
        remoteCommandTargets.append((center.changePlaybackPositionCommand, positionTarget))

        center.changePlaybackRateCommand.supportedPlaybackRates = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
        let rateTarget = center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let self, let e = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsSessionWork else { return }
                await self.setRate(Float(e.playbackRate))
            }
            return .success
        }
        remoteCommandTargets.append((center.changePlaybackRateCommand, rateTarget))
    }

    func detachRemoteCommands() {
        for entry in remoteCommandTargets {
            entry.command.removeTarget(entry.target)
        }
        remoteCommandTargets.removeAll(keepingCapacity: false)
    }

    // MARK: - Artwork

    #if canImport(UIKit)
    func makeArtworkImage(emoji: String?, colorHex: String?) -> UIImage? {
        let resolvedEmoji = emoji ?? "📚"
        let color = Color(hex: colorHex ?? "#3B82F6")
        let view = AudioArtworkView(emoji: resolvedEmoji, color: color)
            .frame(width: 600, height: 600)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2.0
        return renderer.uiImage
    }
    #endif
}

private extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let red = Double((int >> 16) & 0xFF) / 255
        let green = Double((int >> 8) & 0xFF) / 255
        let blue = Double(int & 0xFF) / 255
        self.init(red: red, green: green, blue: blue)
    }
}
