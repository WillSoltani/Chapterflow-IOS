@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
import SwiftUI
import Models
import Networking
import Persistence

/// `@MainActor @Observable` model that drives the audio player UI.
///
/// Owns the ``AudioPlayer`` actor and translates its `AsyncStream` of
/// ``AudioPlaybackUpdate`` events into observable published properties.
/// Also manages:
/// - The audio session, through ``AudioSessionControlling``: taken on the first
///   accepted play, given back when nothing is left to play, and its
///   interruption/route-change/media-reset events (`AudioPlayerModel+AudioSession.swift`).
/// - `MPNowPlayingInfoCenter` (lock screen / Control Center metadata).
/// - `MPRemoteCommandCenter` (headphone and lock-screen transport).
/// - Sleep timer (delegates to ``AudioPlayer``).
/// - Auto-advance configuration.
/// - Session event posting for streak/reading-time.
@MainActor
@Observable
public final class AudioPlayerModel {

    // MARK: - Published state

    public private(set) var phase: AudioPlayerPhase = .idle
    public private(set) var currentGlobalTime: Double = 0
    public private(set) var timeline: AudioTimeline = .init(durations: [])
    public private(set) var currentSegmentIndex: Int = 0
    public private(set) var isPlaying: Bool = false
    public private(set) var plan: AudioNarrationPlan?
    public private(set) var sleepTimer: SleepTimerOption = .off

    /// Playback speed mirrored from `AVQueuePlayer.rate` (set via ``setRate(_:)``).
    public private(set) var rate: Float = 1.0

    // MARK: - Dependencies

    public let player: AudioPlayer
    private let preferences: AppPreferences
    private var offlineDirectory: URL?

    /// The audio session seam (CL-020, CL-085). Stored here because `@Observable`
    /// cannot resolve stored state declared in another file (see `lastPlayRequest`).
    let audioSession: any AudioSessionControlling
    /// Whether THIS player took the session, so only a player that took it gives it back.
    @ObservationIgnored var isAudioSessionActive = false
    /// Whether playback was running when the current interruption began.
    @ObservationIgnored var resumesAfterInterruption = false

    /// The single "offer Listen" predicate (invariant 12): every in-app Listen
    /// control asks ``offersListen`` and nothing else, so one switch (the OD-19
    /// kill switch) can withdraw them all. Injected by the composition root —
    /// AIFeature does not know what an entitlement is. The default is `false`:
    /// an entitlement nobody has confirmed is not Pro (unknown is not empty).
    private let offersListenPredicate: @MainActor () -> Bool
    public var offersListen: Bool { offersListenPredicate() }

    /// The last chapter this model was asked to play, kept so a failure can be
    /// retried with the same identity. See ``retryLastPlay()``, which is in
    /// `AudioPlayerModel+FailureSurface.swift` with the rest of the failure
    /// bar's questions (this file is at its 600-line budget).
    ///
    /// The property and its type stay HERE, together: `@Observable` rewrites
    /// every stored property through a macro expansion that cannot resolve a
    /// nested type declared in an extension in another file. Splitting them
    /// compiles this package and then fails the app target.
    var lastPlayRequest: PlayRequest?

    /// One `play(...)` request, remembered verbatim.
    struct PlayRequest: Sendable, Equatable {
        let bookId: String
        let chapterNumber: Int
        let offlineDirectory: URL?
        let startAt: Double
    }

    // MARK: - Session tracking

    var sessionId: String?

    /// Identity of THIS player's listening accounting, minted once and never
    /// shared — the rule `ReadingSessionController.localSessionId` follows for
    /// reading. A durable outbox row is keyed on book + chapter + this + the
    /// accrual token, and the accrual's token counter restarts at 1: anything
    /// constant here (`"local"`, the book id, a per-chapter `sessionId`) would
    /// give two sittings the SAME row id, and the second would be reported
    /// durable while its measured listening was dropped. Deliberately not
    /// ``sessionId``, re-minted per `play()`: this bank is not chapter-scoped.
    let listeningIdentity = UUID().uuidString

    /// Measured listening time not yet accepted by the server.
    ///
    /// This is WALL-CLOCK elapsed *active* listening, never media position: the
    /// deployed route adds `deltaMs` straight onto the daily total the product
    /// reports as minutes read (`app/app/api/book/_lib/book-metrics-repo.ts:111`),
    /// so anything the listener did not spend would be invented reading time.
    /// Media position runs at `rate`× and jumps on a seek; wall clock neither.
    var listeningAccrual = ReadingSessionAccrual()

    /// The NET-02 clock seam. Production uses the real wall clock.
    let listeningClock: @Sendable () -> Date

    var sessionHeartbeatTask: Task<Void, Never>?
    private var playerUpdatesTask: Task<Void, Never>?
    /// The audio-session event loop (interruptions, route changes, media-services
    /// reset), cancelled and cleared on both boundary paths like every observer here.
    var interruptionTask: Task<Void, Never>?
    /// One observer per lifecycle notification after which this process may not
    /// run again — plural because a single name is not enough (see
    /// `AudioPlayerModel+Platform.setupInterruptionObservers()`).
    var lifecycleFlushTasks: [Task<Void, Never>] = []
    private var prefetchTask: Task<Void, Never>?
    var sessionEventTasks: [UUID: Task<Void, Never>] = [:]
    var remoteCommandTargets: [(command: MPRemoteCommand, target: Any)] = []
    private var lifecycleGeneration: UInt64 = 0
    private var isPausedForSessionBoundary = false
    private var isStoppedForSessionBoundary = false
    @ObservationIgnored
    var beforeResumeActivationForTest: (@MainActor @Sendable () async -> Void)?

    var acceptsSessionWork: Bool {
        !isPausedForSessionBoundary && !isStoppedForSessionBoundary
    }

    // MARK: - Init

    /// Constructing the model touches no audio session: it is taken on the first
    /// accepted play (CL-020), so opening the account scope silences nothing.
    ///
    /// - Parameters:
    ///   - listeningClock: the NET-02 wall-clock seam used to measure
    ///     listening time. Tests inject a controllable clock; production does not.
    ///   - audioSession: the session seam; tests inject a recorder.
    ///   - offersListen: the single "offer Listen" predicate (see ``offersListen``).
    public init(
        player: AudioPlayer,
        preferences: AppPreferences,
        listeningClock: @escaping @Sendable () -> Date = { Date() },
        audioSession: any AudioSessionControlling = SystemAudioSessionController(),
        offersListen: @escaping @MainActor () -> Bool = { false }
    ) {
        self.player = player
        self.preferences = preferences
        self.listeningClock = listeningClock
        self.audioSession = audioSession
        self.offersListenPredicate = offersListen
        self.rate = Float(preferences.audioSpeed)
        playerUpdatesTask = Task { [weak self] in
            await self?.observePlayerUpdates()
        }
        setupRemoteCommands()
        setupInterruptionObservers()
    }

    // MARK: - Public API

    /// Loads and plays a chapter's audio plan.
    /// - Parameters:
    ///   - bookId: The book identifier.
    ///   - chapterNumber: 1-based chapter number.
    ///   - offlineDirectory: Directory that holds downloaded segment files.
    ///   - startAt: Global chapter time to begin from (for position sync with reader).
    public func play(
        bookId: String,
        chapterNumber: Int,
        offlineDirectory: URL? = nil,
        startAt: Double = 0
    ) async {
        guard acceptsSessionWork else { return }
        // Stop the clock BEFORE the load. `play()` runs on every chapter change,
        // and the plan fetch that follows is a round trip in which nothing of
        // the NEW chapter is audible. The actor's own stop (`rebuildQueue`
        // announces one) lands on the FAR side of that fetch, and reaches this
        // model through an `AsyncStream` at that. Parking here is what keeps the
        // fetch itself out of the credited interval: it banks the true tail and
        // never clears, on a route that adds every millisecond it is handed
        // (`book-metrics-repo.ts:111`). A load that FAILS leaves the previous
        // chapter audible and resumes it again below.
        parkListening()
        let generation = lifecycleGeneration
        self.offlineDirectory = offlineDirectory
        // Remembered so the failure this may end in is ACTIONABLE: the user's
        // "Try again" replays exactly this request rather than dropping them
        // back at a bar with no chapter in it (AGENTS §14).
        lastPlayRequest = PlayRequest(
            bookId: bookId,
            chapterNumber: chapterNumber,
            offlineDirectory: offlineDirectory,
            startAt: startAt
        )
        // The session is taken on this accepted play and not before (CL-020); a
        // failure surfaces as a failure phase before any accrual can start.
        guard await activateAudioSession(),
              generation == lifecycleGeneration, acceptsSessionWork else { return }
        phase = .loading
        sessionId = UUID().uuidString
        do {
            try await player.loadChapter(
                bookId: bookId,
                chapterNumber: chapterNumber,
                offlineDirectory: offlineDirectory,
                startAt: startAt
            )
            guard generation == lifecycleGeneration, acceptsSessionWork else {
                throw CancellationError()
            }
            await player.setRate(rate)
            guard generation == lifecycleGeneration, acceptsSessionWork else {
                throw CancellationError()
            }
            let started = await player.play()
            guard generation == lifecycleGeneration, acceptsSessionWork else {
                throw CancellationError()
            }
            // Only a play the actor ACCEPTED may start crediting — the same rule
            // `togglePlayPause` states below, and the one this caller used to be
            // exempt from. ``AudioPlayer/play()`` refuses to announce playback
            // when the queue holds nothing (a chapter whose segment list came
            // back empty, a rebuild that produced no items) and returns `false`
            // there, emitting nothing; starting the wall clock and the 30 s
            // reporting loop anyway invented listening for a chapter that never
            // made a sound, under a mini-player showing a PLAY glyph and a lock
            // screen at rate 0, on a route that performs an unconditional
            // `ADD totalActiveMs` (`book-metrics-repo.ts:111`) and reads no
            // idempotency key. A "start" itself carries no increment, and the
            // deployed route accepts none (`reading-sessions/route.ts:52`) —
            // measuring is the whole of what happens here.
            if started {
                beginListening()
                startHeartbeat()
            } else {
                deactivateAudioSession()  // nothing is queued, so nothing is audible
            }
            // Adopted, not awaited: this load was awaited, so the actor's own
            // state is authoritative NOW, and a chapter played from a download
            // reaches this line before the stream subscription has run at all
            // (see `AudioPlayerModel+PlayerStream.swift`). `handle` is the same
            // path the stream drives, so a later announcement changes nothing.
            let loaded = await player.currentState
            if let loadedPlan = loaded.plan {
                handle(.planLoaded(loadedPlan, loaded.timeline))
            }
            if started { handle(.playingChanged(true)) }
            // Gated in the actor (CL-083): only a DOWNLOADED next chapter is
            // queued here; a streamed one waits until the listener has earned it.
            prefetchTask?.cancel()
            prefetchTask = Task { [player] in await player.prefetchNextChapter() }
        } catch {
            if generation == lifecycleGeneration, acceptsSessionWork,
               !(error is CancellationError) {
                // Named, not swallowed. A connectivity failure gets its own
                // phase because its remedy is different, and BOTH failures are
                // now shown: the mini-player used to gate on a loaded plan, so
                // a failed load left the tapped Listen producing nothing at all.
                phase = AudioPlayerPhase.forFailure(error)
                if isPlaying {
                    // Only a plan that ARRIVES rebuilds the queue, so a failed
                    // load leaves the previous chapter audible. `parkListening()`
                    // above stopped the clock for a silent load; this one is not
                    // silent, and measuring it as zero loses real listening on
                    // exactly the offline commute this package protects. It is
                    // reported against the chapter actually loaded, not the one
                    // that failed (``AudioPlayer/remoteListeningContext``).
                    resumeListening()
                    startHeartbeat()
                } else {
                    deactivateAudioSession()  // nothing is audible (CL-020)
                }
            }
        }
    }

    // `togglePlayPause()`, `seek(to:)`, `skipForward()` and `skipBackward()`
    // live in `AudioPlayerModel+AudioSession.swift` (this file is at its 600-line
    // budget); they write none of this model's published state.

    public func setRate(_ newRate: Float) async {
        guard acceptsSessionWork else { return }
        observeListening()
        rate = newRate
        preferences.audioSpeed = Double(newRate)
        await player.setRate(newRate)
    }

    public func setSleepTimer(_ option: SleepTimerOption) async {
        guard acceptsSessionWork else { return }
        sleepTimer = option
        await player.setSleepTimer(option)
    }

    // MARK: - Failure surface
    //
    // Everything the failure bar ASKS — ``showMiniPlayer``, ``canRetryPlayback``,
    // ``canDismissPlaybackFailure`` — and the retry it offers are in
    // `AudioPlayerModel+FailureSurface.swift`. The one member below stays because
    // it WRITES this model's published state, whose setters are `private(set)`
    // and therefore reachable only from this file.

    /// Dismisses a failed player, returning it to `.idle` so the bar goes away.
    ///
    /// Without this a single failed Listen left "Audio unavailable" pinned above
    /// the tab bar in EVERY tab for the rest of the session, with no control
    /// that could remove it — the mini-player shows on `phase != .idle` and no
    /// path but a successful load ever left a failure phase. A user who has read
    /// the message and does not want to retry must be able to put it away.
    ///
    /// Refused unless ``canDismissPlaybackFailure`` — it is not a second stop
    /// button, and it must never be able to hide audio that is playing.
    /// Measured listening is untouched — the accrual keeps whatever it banked,
    /// and the chapter is forgotten only because there is nothing left on
    /// screen to retry from.
    public func dismissPlaybackFailure() {
        guard acceptsSessionWork, canDismissPlaybackFailure else { return }
        stopHeartbeat()
        parkListening()
        phase = .idle
        plan = nil
        lastPlayRequest = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// Reversibly quiesces all playback entry points and joins the retained
    /// account work owned by this model. The loaded plan remains isolated in
    /// this scope so a failed sign-out can resume it.
    @discardableResult
    public func pauseForSessionBoundary() async -> Bool {
        guard !isStoppedForSessionBoundary else { return false }
        guard !isPausedForSessionBoundary else { return false }

        lifecycleGeneration &+= 1
        isPausedForSessionBoundary = true
        parkListening()
        stopHeartbeat()

        var tasks: [Task<Void, Never>] = []
        if let task = playerUpdatesTask { tasks.append(task) }
        if let task = interruptionTask { tasks.append(task) }
        tasks.append(contentsOf: lifecycleFlushTasks)
        if let task = prefetchTask { tasks.append(task) }
        tasks.append(contentsOf: sessionEventTasks.values)
        tasks.forEach { $0.cancel() }

        playerUpdatesTask = nil
        interruptionTask = nil
        lifecycleFlushTasks.removeAll(keepingCapacity: false)
        prefetchTask = nil
        sessionEventTasks.removeAll(keepingCapacity: false)
        detachRemoteCommands()

        let shouldResumePlayback = await player.pauseForSessionBoundary()
        for task in tasks { await task.value }

        isPlaying = false
        updateNowPlayingPlayingState(false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        return shouldResumePlayback
    }

    /// Restores the same isolated account scope after a cancelled sign-out.
    public func resumeAfterSessionBoundary(shouldResumePlayback: Bool) async {
        guard !isStoppedForSessionBoundary, isPausedForSessionBoundary else { return }

        let pausedGeneration = lifecycleGeneration
        await player.resumeAfterSessionBoundary()
        await beforeResumeActivationForTest?()
        guard pausedGeneration == lifecycleGeneration,
              !isStoppedForSessionBoundary,
              isPausedForSessionBoundary
        else { return }

        lifecycleGeneration &+= 1
        isPausedForSessionBoundary = false
        let resumedGeneration = lifecycleGeneration

        // No session activation here: only the play below, if there is one, takes it.
        playerUpdatesTask = Task { [weak self] in
            await self?.observePlayerUpdates()
        }
        setupRemoteCommands()
        setupInterruptionObservers()

        await player.setRate(rate)
        guard resumedGeneration == lifecycleGeneration, acceptsSessionWork else { return }
        await player.setSleepTimer(sleepTimer)
        guard resumedGeneration == lifecycleGeneration, acceptsSessionWork else { return }
        if let plan {
            updateNowPlaying(plan: plan, time: currentGlobalTime, timeline: timeline)
        }
        if shouldResumePlayback {
            guard await activateAudioSession(),
                  resumedGeneration == lifecycleGeneration, acceptsSessionWork else { return }
            let resumed = await player.play()
            guard resumedGeneration == lifecycleGeneration, acceptsSessionWork else { return }
            // The boundary pause keeps the plan and the queue, so this play is
            // normally honoured — but "normally" is not evidence, and the four
            // lines below state playback on four surfaces at once (the model,
            // the lock screen, the accrual and the 30 s reporting loop). If the
            // actor refused, all four would be claims about silence.
            guard resumed else { return }
            isPlaying = true
            updateNowPlayingPlayingState(true)
            resumeListening()
            startHeartbeat()
        }
    }

    /// Irreversibly stops this account's playback work and clears all state
    /// that could otherwise remain visible after an account transition.
    ///
    /// A failed sign-out must use a reversible pause path instead. This method
    /// is reserved for a finalized session boundary and is safe to call more
    /// than once.
    public func stopForSessionBoundary() async {
        lifecycleGeneration &+= 1
        parkListening()
        isPausedForSessionBoundary = true
        isStoppedForSessionBoundary = true

        var tasks: [Task<Void, Never>] = []
        if let task = sessionHeartbeatTask { tasks.append(task) }
        if let task = playerUpdatesTask { tasks.append(task) }
        if let task = interruptionTask { tasks.append(task) }
        tasks.append(contentsOf: lifecycleFlushTasks)
        if let task = prefetchTask { tasks.append(task) }
        tasks.append(contentsOf: sessionEventTasks.values)
        tasks.forEach { $0.cancel() }

        sessionHeartbeatTask = nil
        playerUpdatesTask = nil
        interruptionTask = nil
        lifecycleFlushTasks.removeAll(keepingCapacity: false)
        prefetchTask = nil
        sessionEventTasks.removeAll(keepingCapacity: false)

        detachRemoteCommands()

        await player.stopForSessionBoundary()
        for task in tasks { await task.value }

        // Every post that was on the wire has now answered, so the accrual holds
        // exactly what nothing has recorded. It belongs to the LEAVING account,
        // so it is written to that account's own outbox and never transmitted
        // here — a request made now would be authorized as whoever signs in
        // next. The row drains when account A signs back in.
        await persistUnpostedListening()

        phase = .idle
        currentGlobalTime = 0
        timeline = .init(durations: [])
        currentSegmentIndex = 0
        isPlaying = false
        plan = nil
        sleepTimer = .off
        rate = 1.0
        offlineDirectory = nil
        // Not something the next account may retry into.
        lastPlayRequest = nil
        sessionId = nil
        // The account is gone, so nothing may stay in memory to be posted with
        // the NEXT account's credentials. What was measured has already been
        // offered to account A's own outbox above; anything the outbox refused
        // is unrecoverable and is dropped rather than credited to the next user.
        listeningAccrual = ReadingSessionAccrual()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        resumesAfterInterruption = false
        deactivateAudioSession()
    }

    // MARK: - Observer loop
    //
    // `observePlayerUpdates()` lives in `AudioPlayerModel+PlayerStream.swift`
    // (this file is at its 600-line budget) with the note on why an AWAITED
    // load adopts the actor's snapshot instead of waiting for the stream.

    func handle(_ update: AudioPlaybackUpdate) {
        guard acceptsSessionWork else { return }
        switch update {
        case .planLoaded(let newPlan, let newTimeline):
            plan = newPlan
            timeline = newTimeline
            phase = .ready
            updateNowPlaying(plan: newPlan, time: currentGlobalTime, timeline: newTimeline)

        case .timeUpdated(let globalTime, let segIdx):
            currentGlobalTime = globalTime
            currentSegmentIndex = segIdx
            updateNowPlayingTime(globalTime)

        case .playingChanged(let playing):
            // The actor is authoritative for playback intent, so this is also
            // the authoritative edge for "is the user listening right now?" —
            // an interruption or an unplugged headphone stops crediting here.
            if playing != isPlaying {
                if playing { resumeListening() } else { parkListening() }
            }
            isPlaying = playing
            if playing {
                // Every path that starts audio restarts reporting, not just
                // `play()`: a chapter boundary stops the heartbeat
                // (`.chapterEnded` below) and the actor then auto-advances on
                // its own, so without this the rest of the session measured time
                // nothing ever posted. `startHeartbeat()` cancels the previous
                // loop, so repeated play/pause cannot stack two loops.
                startHeartbeat()
            }
            updateNowPlayingPlayingState(playing)

        case .rateChanged(let r):
            // Re-anchor: banked time is wall clock, so rate never scales it.
            observeListening()
            rate = r

        case .segmentChanged(let idx):
            currentSegmentIndex = idx

        case .chapterEnded:
            isPlaying = false
            parkListening()
            postAccruedListening("end")
            stopHeartbeat()

        case .playbackEnded:
            // Nothing is queued to play: give the session back (CL-020).
            isPlaying = false
            parkListening()
            deactivateAudioSession()

        case .error(let msg):
            endPlayback(in: .error(msg))

        case .failed(let failurePhase):
            // The offline phases a mid-chapter connectivity loss lands in, and a
            // refresh that could not be made (CL-084): terminal on exactly the
            // same terms as `.error`.
            endPlayback(in: failurePhase)

        case .recovering:
            // A presigned URL expired: the actor is refetching the plan and
            // rebuilding the queue, and nothing is audible until it announces
            // playback again. Both consequences are honesty, not polish. The
            // player must not claim to be playing — the lock screen would show a
            // running chapter over silence — and the accrual must stop, or a
            // slow refetch is folded into the next post and added to the daily
            // total (`book-metrics-repo.ts:111`) as time never spent.
            phase = .recovering
            isPlaying = false
            parkListening()
            updateNowPlayingPlayingState(false)
        }
    }

    /// Terminal: the end of a session. Bank what was heard, offer it once, stop
    /// measuring. Left measuring, a dead player kept offering 30 s every 30 s for
    /// as long as the app stayed foregrounded, on a route that adds every
    /// delivery (`book-metrics-repo.ts:111`).
    ///
    /// Treating it as terminal is only SAFE because the emitter stops the
    /// transport first: `handleItemFailure(error:)` pauses the `AVQueuePlayer`
    /// and clears the actor's playback intent BEFORE it announces, so
    /// `.playingChanged(false)` arrives just ahead of this and parks the accrual
    /// at the last audible instant. Nothing here guesses at the player's state.
    /// Nothing is audible after it, so the session is given back (CL-020).
    func endPlayback(in failurePhase: AudioPlayerPhase) {
        phase = failurePhase
        isPlaying = false
        parkListening()
        postAccruedListening("end")
        stopHeartbeat()
        updateNowPlayingPlayingState(false)
        deactivateAudioSession()
    }

    // MARK: - OS integration lives in AudioPlayerModel+Platform.swift
    //
    // `setupInterruptionObservers()`, the Now Playing writers and
    // `setupRemoteCommands()` / `detachRemoteCommands()` are there with the rest
    // of the OS-integration surface; they are lock-screen metadata and system
    // notifications only, and neither measures nor posts listening time. Every
    // registration they make is balanced by the two boundary paths above, which
    // cancel and clear `interruptionTask` and every `lifecycleFlushTasks` /
    // `remoteCommandTargets` entry before this
    // model is released — which is why those handles stay here.

    /// Deterministic package-test evidence that every retained lifecycle task
    /// and command target has been detached.
    var hasRetainedSessionWorkForTest: Bool {
        sessionHeartbeatTask != nil || playerUpdatesTask != nil ||
            interruptionTask != nil || !lifecycleFlushTasks.isEmpty || prefetchTask != nil ||
            !sessionEventTasks.isEmpty || !remoteCommandTargets.isEmpty
    }
}
