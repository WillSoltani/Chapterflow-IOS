@preconcurrency import AVFoundation
import Foundation
import Models

// MARK: - Transport and intent
//
// Relocated from `AudioPlayer.swift` (which is at its 600-line budget) because
// these members are one subject: what the listener asked for, what
// `AVQueuePlayer` is doing, and the rules that keep the two in step.
//
// The distinction this file exists to hold:
//
//  • LISTENER INTENT (`playbackIntent`) — does the user want audio. Formed and
//    withdrawn only by ``AudioPlayer/play()`` and ``AudioPlayer/pause()``.
//  • TRANSPORT REQUEST (`isPlaybackRequested`) — is this actor asking the queue
//    player to run right now. Cleared by every stop, including the ones this
//    actor makes for its own reasons.
//
// They used to be one flag, and the recovery paid for it: a recovery must stop
// the transport (the queue keeps rolling into the segments behind a failed one)
// without destroying what the listener asked for, and the actor SUSPENDS across
// the plan refetch — a window tens of seconds long against a dead link — with
// both transports live and no phase guard on either. Reading the single flag on
// the far side answered every recovered chapter with silence; snapshotting it
// beforehand answered the listener's newest instruction with an older one. The
// answer is neither: the intent is never destroyed, every stop that is not the
// listener's says so, and the path that made such a stop reconciles the
// transport back to the intent when its window closes.
extension AudioPlayer {

    // MARK: - Listener intent

    /// Starts playback — and announces it ONLY when there is something to play.
    ///
    /// The guard is the difference between a measurement and an invention. This
    /// actor's `.playingChanged(true)` is the single edge that starts
    /// ``AudioPlayerModel``'s wall-clock accrual and its 30 s reporting loop, and
    /// the deployed route performs an unconditional `ADD totalActiveMs :delta`
    /// (`app/app/api/book/_lib/book-metrics-repo.ts:111`) on the number the
    /// product shows as minutes read. Without the guard, a `play()` after a load
    /// that FAILED — the lock-screen play button, `togglePlayPause`, an
    /// interruption ending with `.shouldResume` — announced playback over an
    /// empty `AVQueuePlayer` and billed every silent minute that followed, on a
    /// chapter the listener never heard a second of.
    ///
    /// Both conditions are needed: `plan` proves a chapter was resolved,
    /// `currentItem` proves the queue actually holds it (a rebuild that produced
    /// no items, a chapter whose every segment was dropped). Nothing is emitted
    /// when they fail — silence is the truth, and the model keeps whatever
    /// failure phase it is already showing.
    ///
    /// This is also one of the two places listener intent is FORMED, and it is
    /// formed on the far side of that guard: a refused play must not leave an
    /// intent behind for ``reconcileTransportToIntent()`` to act on later.
    ///
    /// - Returns: whether playback was actually announced. Every caller that
    ///   reaches this from the lock screen, `togglePlayPause` or an interruption
    ///   ending with `.shouldResume` may discard it — they start nothing
    ///   themselves and wait for `.playingChanged(true)` like everyone else. The
    ///   two that may NOT are the ones that credit listening on the strength of
    ///   their own call:
    ///   ``AudioPlayerModel/play(bookId:chapterNumber:offlineDirectory:startAt:)``
    ///   and ``AudioPlayerModel/resumeAfterSessionBoundary(shouldResumePlayback:)``.
    ///   The refusal above is what keeps silence off a route that adds every
    ///   millisecond it is handed, and it is worth nothing if the caller starts
    ///   the wall clock regardless — which is precisely what the Listen entry
    ///   point used to do.
    /// Whether ``play()`` would be accepted right now: a plan is loaded and the
    /// queue still holds an item. Lets the model decline to take the audio
    /// session for a play that would be refused (CL-020).
    var hasPlayableQueue: Bool { plan != nil && player.currentItem != nil }

    @discardableResult
    public func play() -> Bool {
        guard acceptsSessionWork else { return false }
        guard plan != nil, player.currentItem != nil else {
            playbackIntent = false
            isPlaybackRequested = false
            return false
        }
        playbackIntent = true
        isPlaybackRequested = true
        player.play()
        emit(.playingChanged(true))
        return true
    }

    /// Stops playback at the listener's word — intent included.
    ///
    /// The counterpart of `play()`: this is a WITHDRAWAL, so it is the one stop
    /// that clears `playbackIntent`. A recovery in flight reads that intent when
    /// its window closes, which is what makes a pause given while "Reconnecting…"
    /// is on screen stand instead of being undone tens of seconds later.
    public func pause() {
        guard acceptsSessionWork else { return }
        playbackIntent = false
        isPlaybackRequested = false
        player.pause()
        emit(.playingChanged(false))
    }

    /// Answers a media-services reset: stops at the listener's word, then
    /// rebuilds the queue from FRESH items at the same position.
    ///
    /// After a reset every `AVPlayerItem` this actor built belongs to a media
    /// server that no longer exists, so the queue would play nothing. Rebuilding
    /// it here — without playing — is what lets the listener's next tap work
    /// (CL-085). Intent is withdrawn by the `pause()`: nothing resumes on its own.
    public func rebuildAfterMediaServicesReset() async {
        guard acceptsSessionWork else { return }
        pause()
        guard plan != nil else { return }
        let (segment, localOffset) = timeline.position(at: currentGlobalTime)
        await rebuildQueue(from: segment, localOffset: localOffset)
    }

    // MARK: - Transport, without touching intent

    /// Stops the queue player for THIS ACTOR's own reasons, and says so.
    ///
    /// Used by a queue rebuild and by the expiry recovery — stops the listener
    /// never asked for. Two rules make it safe:
    ///
    ///  • `playbackIntent` is untouched, so the instruction the listener gave
    ///    survives the stop and can be answered when the window closes.
    ///  • The stop is ANNOUNCED whenever anything could still believe playback
    ///    was running. `.playingChanged(false)` is what parks
    ///    ``AudioPlayerModel``'s accrual, stops the 30 s heartbeat and repaints
    ///    the lock screen; a silent stop leaves all three crediting silence to a
    ///    route that adds every millisecond it is handed
    ///    (`book-metrics-repo.ts:111`).
    ///
    /// When neither the request nor the player was running, nobody could hold
    /// that belief, so the stop is provably invisible and nothing is emitted —
    /// which keeps a first load, whose rebuild starts from an idle player, from
    /// announcing a stop that never happened.
    func suspendTransport() {
        let couldBelievePlaying = isPlaybackRequested || player.timeControlStatus != .paused
        isPlaybackRequested = false
        player.pause()
        if couldBelievePlaying { emit(.playingChanged(false)) }
    }

    /// Puts the transport back in step with what the listener asked for.
    ///
    /// The close of every window a ``suspendTransport()`` opened: the recovery's
    /// refetch, and the queue rebuild inside a cross-segment seek. It is not a
    /// second `play()` — it re-announces nothing that is already true, so a play
    /// that landed inside the window (the actor suspends, and both transports
    /// stay live) is left exactly as it is rather than being announced twice.
    ///
    /// Both directions are reconciliations. An intent left set over a stopped
    /// player bills invented minutes under a UI claiming playback; a transport
    /// left running under a withdrawn intent is audio with no control anywhere
    /// in the app to stop it.
    func reconcileTransportToIntent() {
        guard acceptsSessionWork else { return }
        guard playbackIntent else {
            if isPlaybackRequested || player.timeControlStatus != .paused {
                suspendTransport()
            }
            return
        }
        guard !isPlaybackRequested else { return }
        play()
    }

    // MARK: - Queue

    /// Rebuilds the AVQueuePlayer queue starting from `segmentStartIndex`.
    /// Creates fresh AVPlayerItems from the plan's URLs (or local overrides).
    ///
    /// The opening stop is a real one — the items being torn down here may be
    /// audible, and this function suspends (the in-segment seek below) with the
    /// queue empty — so it goes through ``suspendTransport()`` rather than the
    /// raw `player.pause()` it used to be. Callers own the far side: whoever
    /// wants the audio back calls ``reconcileTransportToIntent()`` (a seek,
    /// a recovery) or forms a new intent with ``play()`` (a chapter boundary,
    /// ``AudioPlayerModel/play(bookId:chapterNumber:offlineDirectory:startAt:)``).
    func rebuildQueue(from segmentStartIndex: Int, localOffset: Double) async {
        guard acceptsSessionWork, let plan else { return }
        queueRebuildsForTest += 1

        suspendTransport()
        player.removeAllItems()
        segmentIndex = [:]
        queueStartSegmentIndex = segmentStartIndex

        let segments = plan.segments.dropFirst(segmentStartIndex)
        for (offset, segment) in segments.enumerated() {
            let item = AVPlayerItem(asset: asset(for: segment))
            segmentIndex[ObjectIdentifier(item)] = segmentStartIndex + offset
            player.insert(item, after: nil)
        }

        // Seek within the first segment if needed.
        if localOffset > 0 {
            let cmTime = CMTime(seconds: localOffset, preferredTimescale: 1000)
            await player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
            guard acceptsSessionWork else { return }
        }

        chapterEndReported = false
    }

    /// The asset one segment is played from.
    ///
    /// A DOWNLOADED segment needs more than its URL. The download store names
    /// its files after the audio object they hold, with no extension, and
    /// `AVURLAsset` refuses such a URL outright — measured on this toolchain as
    /// `AVFoundationErrorDomain -11828`, "This media format is not supported" —
    /// so a queue built with a bare `AVPlayerItem(url:)` over downloaded files
    /// plays nothing at all. `AVURLAssetOverrideMIMETypeKey` (public since iOS
    /// 17; this app targets iOS 18) is what opens it.
    ///
    /// The hint is the RECORDED one rather than a constant because a wrong hint
    /// does not degrade, it fails: `audio/mpeg` over MPEG-4 bytes was measured
    /// as `-11800`, "The operation could not be completed". A segment is
    /// therefore played with the type its own download recorded, or with no
    /// override at all.
    private func asset(for segment: AudioSegment) -> AVURLAsset {
        let url = resolvedURL(for: segment)
        guard let mediaType = offlineMediaTypes[segment.segmentId], url.isFileURL else {
            return AVURLAsset(url: url)
        }
        return AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: mediaType])
    }

    /// Returns the local URL if the segment is cached, otherwise the presigned URL.
    private func resolvedURL(for segment: AudioSegment) -> URL {
        if let dir = offlineDirectory,
           let local = remoteRepository.localURL(for: segment.segmentId, in: dir) {
            return local
        }
        return segment.url
    }

    // MARK: - Segment tracking

    func currentSegmentIndex() -> Int {
        guard let item = player.currentItem else { return queueStartSegmentIndex }
        return segmentIndex[ObjectIdentifier(item)] ?? queueStartSegmentIndex
    }

    // MARK: - Rate and seeking

    /// Records the speed the listener chose — WITHOUT starting anything.
    ///
    /// A speed is not a transport instruction, and this was the third writer of
    /// the transport, outside the discipline the rest of this file keeps. It
    /// assigned `player.rate` unconditionally, and assigning a non-zero rate to
    /// a PAUSED `AVQueuePlayer` holding an item starts it (verified against
    /// AVFoundation: `rate = 1.0` on a paused player drives
    /// `timeControlStatus` off `.paused`). So changing speed while paused —
    /// `NowPlayingView`'s speed control, and `AudioPlayerModel`'s
    /// `resumeAfterSessionBoundary`, which sets the rate BEFORE it decides
    /// whether to resume — started audio with `playbackIntent == false`,
    /// `isPlaybackRequested == false`, `isPlaying == false` in the model and a
    /// lock screen reporting rate 0: real listening lost by an accrual that was
    /// never started, under a mini-player showing a PLAY glyph, with no in-app
    /// control matching what the device was doing.
    ///
    /// `defaultRate` is where the choice is kept instead: it changes nothing
    /// about what the player is doing now, and ``play()`` starts at it — so the
    /// listener's speed survives a pause, and a chapter starts at the speed they
    /// chose rather than at 1× (`AudioPlayerModel.play(bookId:…)` sets the rate
    /// and then calls `play()`, which used to reset it).
    ///
    /// A non-positive rate is refused rather than passed on: it is a STOP, not a
    /// speed, and this actor's stops go through ``pause()`` or
    /// ``suspendTransport()`` so that something is announced. Assigned here it
    /// would stop the audio with the model, the lock screen and the 30 s
    /// heartbeat all still claiming playback.
    public func setRate(_ rate: Float) {
        guard acceptsSessionWork, rate > 0 else { return }
        player.defaultRate = rate
        if isPlaybackRequested { player.rate = rate }
        emit(.rateChanged(rate))
    }

    /// Seeks to an exact global chapter time, crossing segment boundaries as needed.
    ///
    /// This is the LISTENER's entry point — the scrubber, the two 15 s skips, the
    /// lock screen's `changePlaybackPosition` target — so a seek made while a
    /// recovery window is open is recorded as the position that window owes them.
    /// The recovery restores a position snapshotted before its refetch, and
    /// without this it silently overwrote the one the listener had just chosen:
    /// the label moved, and tens of seconds later the chapter came back at the
    /// old place with nothing said. ``seekInternal(to:)`` is deliberately NOT
    /// where this lives — the recovery itself restores through it.
    public func seek(to globalTime: Double) async {
        guard acceptsSessionWork else { return }
        if isRecovering { seekRequestedDuringRecovery = globalTime }
        await seekInternal(to: globalTime)
    }

    func seekInternal(to globalTime: Double) async {
        guard acceptsSessionWork else { return }
        let (targetSeg, localOffset) = timeline.position(at: globalTime)
        let currentSeg = currentSegmentIndex()

        if targetSeg == currentSeg {
            // Seek within the current segment.
            let cmTime = CMTime(seconds: localOffset, preferredTimescale: 1000)
            await player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
            guard acceptsSessionWork else { return }
        } else {
            // Target is a different segment — rebuild from there, then give the
            // listener back what they asked for.
            //
            // The restore used to be `timeControlStatus == .playing`, read
            // before the rebuild and replayed with a raw `player.play()`. That
            // answers NO for an item still buffering
            // (`.waitingToPlayAtSpecifiedRate`) — so a seek made in that state
            // stopped the audio for good, silently, while the model, the lock
            // screen and the 30 s heartbeat all went on claiming playback. The
            // intent cannot be misread that way, and the stop that precedes it
            // is now announced.
            await rebuildQueue(from: targetSeg, localOffset: localOffset)
            guard acceptsSessionWork else { return }
            reconcileTransportToIntent()
        }
        currentGlobalTime = globalTime
        emit(.timeUpdated(globalTime: globalTime, segmentIndex: targetSeg))
    }

    /// Skips forward by 15 seconds (crosses segment boundaries transparently).
    public func skipForward() async {
        guard acceptsSessionWork else { return }
        let newTime = Swift.min(currentGlobalTime + 15, timeline.totalDuration)
        await seek(to: newTime)
    }

    /// Skips backward by 15 seconds (crosses segment boundaries transparently).
    public func skipBackward() async {
        guard acceptsSessionWork else { return }
        let newTime = Swift.max(currentGlobalTime - 15, 0)
        await seek(to: newTime)
    }
}
