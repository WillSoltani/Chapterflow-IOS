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
/// - `AVAudioSession` category and interruption/route-change handling.
/// - `MPNowPlayingInfoCenter` (lock screen / Control Center metadata).
/// - `MPRemoteCommandCenter` (headphones, CarPlay, lock-screen transport).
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

    /// Whether this model's mini-player bar should be shown above the tab bar.
    ///
    /// Deliberately NOT gated on a loaded plan any more. `plan` is nil for every
    /// load that has not succeeded yet — including one that never will — so the
    /// old gate made a failed Listen produce nothing at all: no bar, no message,
    /// no way to retry, which is the silent failure AGENTS §14 forbids. The
    /// phase is the honest gate: `.idle` means nothing was asked for.
    public var showMiniPlayer: Bool { phase != .idle }

    // MARK: - Dependencies

    public let player: AudioPlayer
    private let preferences: AppPreferences
    private var offlineDirectory: URL?

    /// The last chapter this model was asked to play, kept so a failure can be
    /// retried with the same identity. See ``retryLastPlay()``.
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
    /// accrual token, and the accrual numbers its intervals from a counter that
    /// restarts at 1: anything constant here (`"local"`, the book id, a
    /// per-chapter `sessionId` a re-entered chapter mints again) would give two
    /// sittings the SAME row id, and the second would be reported durable while
    /// its measured listening was dropped. Deliberately not ``sessionId``, which
    /// is re-minted per `play()`: the bank it identifies is not chapter-scoped.
    let listeningIdentity = UUID().uuidString

    /// Measured listening time not yet accepted by the server.
    ///
    /// This is WALL-CLOCK elapsed *active* listening, never media position: the
    /// deployed route adds `deltaMs` straight onto the same daily total the
    /// product reports as minutes read
    /// (`app/app/api/book/_lib/book-metrics-repo.ts:111`), so anything the
    /// listener did not actually spend would be invented reading time. Media
    /// position runs at `rate`× and jumps on a seek; wall clock does neither.
    var listeningAccrual = ReadingSessionAccrual()

    /// The NET-02 clock seam. Production uses the real wall clock.
    let listeningClock: @Sendable () -> Date

    var sessionHeartbeatTask: Task<Void, Never>?
    private var playerUpdatesTask: Task<Void, Never>?
    private var audioSessionSetupTask: Task<Void, Never>?
    var interruptionTask: Task<Void, Never>?
    var routeChangeTask: Task<Void, Never>?
    /// Media-services reset and app-backgrounding observers. Registered with the
    /// same balance rule as every other observer here: created in one place,
    /// cancelled and cleared on both boundary paths before the model is released.
    var mediaResetTask: Task<Void, Never>?
    /// One observer per lifecycle notification after which this process may not
    /// run again. Plural because a single name is not enough: see
    /// `AudioPlayerModel+Platform.setupInterruptionObservers()`.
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

    /// - Parameter listeningClock: the NET-02 wall-clock seam used to measure
    ///   listening time. Tests inject a controllable clock; production does not.
    public init(
        player: AudioPlayer,
        preferences: AppPreferences,
        listeningClock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.player = player
        self.preferences = preferences
        self.listeningClock = listeningClock
        self.rate = Float(preferences.audioSpeed)
        audioSessionSetupTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, self.acceptsSessionWork else { return }
            self.setupAudioSession()
        }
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
        // and the load is silent: `AudioPlayer.loadChapter` fetches the plan and
        // `rebuildQueue` pauses the queue player (`AudioPlayer.swift:210`)
        // without emitting `.playingChanged(false)`, so nothing else parks the
        // accrual. Left measuring, the very next `.rateChanged` below folds
        // [last observation of the OLD chapter → now] in one go — the real tail
        // PLUS the whole plan fetch and queue rebuild, seconds of silence the
        // app never measured — and the deployed route adds every millisecond it
        // is handed (`book-metrics-repo.ts:111`). Parking banks the true tail,
        // makes that fold a no-op (`observeListening` guards on `isMeasuring`),
        // and leaves `beginListening()` to credit only from the new chapter's
        // first instant. It does NOT discard: `park` banks, it never clears.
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
            await player.play()
            guard generation == lifecycleGeneration, acceptsSessionWork else {
                throw CancellationError()
            }
            // A "start" carries no increment, and the deployed route accepts
            // none (`reading-sessions/route.ts:52`). Begin measuring instead.
            beginListening()
            startHeartbeat()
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
            }
        }
    }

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
            await player.play()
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

    /// Replays the last chapter this model was asked to play.
    ///
    /// This is what makes a failure actionable rather than terminal. It is a
    /// no-op when nothing has been requested, and it goes through ``play(bookId:chapterNumber:offlineDirectory:startAt:)``
    /// unchanged, so a retry re-parks the accrual and re-honours the session
    /// boundary exactly as the first attempt did — a retry must not become a
    /// second, subtly different entry point.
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
    /// failure surfaces offer a "Try again" control at all: a button that
    /// provably cannot do anything is worse than no button (AGENTS §3).
    public var canRetryPlayback: Bool { lastPlayRequest != nil }

    /// Dismisses a failed player, returning it to `.idle` so the bar goes away.
    ///
    /// Without this a single failed Listen left "Audio unavailable" pinned above
    /// the tab bar in EVERY tab, for the rest of the session, with no control
    /// that could remove it — the mini-player shows on `phase != .idle` and no
    /// path but a successful load ever left a failure phase. A user who has
    /// read the message and does not want to retry has to be able to put it
    /// away.
    ///
    /// Refused unless the player is actually showing a failure: this is not a
    /// second stop button, and it must never be able to hide audio that is
    /// playing. Measured listening is untouched — the accrual keeps whatever it
    /// banked, and the chapter is forgotten only because there is nothing left
    /// on screen to retry from.
    public func dismissPlaybackFailure() {
        guard acceptsSessionWork, phase.isFailure else { return }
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
        if let task = audioSessionSetupTask { tasks.append(task) }
        if let task = interruptionTask { tasks.append(task) }
        if let task = routeChangeTask { tasks.append(task) }
        if let task = mediaResetTask { tasks.append(task) }
        tasks.append(contentsOf: lifecycleFlushTasks)
        if let task = prefetchTask { tasks.append(task) }
        tasks.append(contentsOf: sessionEventTasks.values)
        tasks.forEach { $0.cancel() }

        playerUpdatesTask = nil
        audioSessionSetupTask = nil
        interruptionTask = nil
        routeChangeTask = nil
        mediaResetTask = nil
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

        audioSessionSetupTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, self.acceptsSessionWork else { return }
            self.setupAudioSession()
        }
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
            await player.play()
            guard resumedGeneration == lifecycleGeneration, acceptsSessionWork else { return }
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
        if let task = audioSessionSetupTask { tasks.append(task) }
        if let task = interruptionTask { tasks.append(task) }
        if let task = routeChangeTask { tasks.append(task) }
        if let task = mediaResetTask { tasks.append(task) }
        tasks.append(contentsOf: lifecycleFlushTasks)
        if let task = prefetchTask { tasks.append(task) }
        tasks.append(contentsOf: sessionEventTasks.values)
        tasks.forEach { $0.cancel() }

        sessionHeartbeatTask = nil
        playerUpdatesTask = nil
        audioSessionSetupTask = nil
        interruptionTask = nil
        routeChangeTask = nil
        mediaResetTask = nil
        lifecycleFlushTasks.removeAll(keepingCapacity: false)
        prefetchTask = nil
        sessionEventTasks.removeAll(keepingCapacity: false)

        detachRemoteCommands()

        await player.stopForSessionBoundary()
        for task in tasks { await task.value }

        // Every post that was on the wire has now answered, so the accrual holds
        // exactly what nothing has recorded. It belongs to the account that is
        // LEAVING, so it is written to that account's own outbox — never
        // transmitted here, because a request made now would be authorized as
        // whoever signs in next. The row drains when account A signs back in.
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
        // The leaving account's chapter is not something the next account may
        // retry into.
        lastPlayRequest = nil
        sessionId = nil
        // The account is gone, so nothing may stay in memory to be posted with
        // the NEXT account's credentials. What was measured has already been
        // offered to account A's own outbox above; anything the outbox refused
        // is genuinely unrecoverable — there is no live scope left to hold it —
        // and is dropped rather than credited to whoever signs in next.
        listeningAccrual = ReadingSessionAccrual()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        #if canImport(UIKit)
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
        #endif
    }

    // MARK: - Observer loop

    private func observePlayerUpdates() async {
        for await update in await player.updates() {
            handle(update)
        }
    }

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
                // `play()`. A chapter boundary stops the heartbeat (`.chapterEnded`
                // below) and the actor then auto-advances on its own; without this
                // the rest of the session measured time nothing ever posted, and it
                // died with the process. `startHeartbeat()` cancels the previous
                // loop first, so a repeated play/pause cannot stack two loops.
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

        case .error(let msg):
            // Terminal, and therefore the same honesty as `.recovering` below
            // for a stronger reason. `AudioPlayer+RepositoryWork.handleItemFailure`
            // emits this DIRECTLY for every failure `isLikelyExpiry` rejects — an
            // AVFoundation decode failure, a nil error — and never calls
            // `pause()`, so no `.playingChanged(false)` follows it and nothing
            // else parks the accrual or stops the reporting loop. Left as it
            // was, a dead player kept measuring and the heartbeat kept offering
            // 30 s every 30 s for as long as the model lived and the app stayed
            // foregrounded; the deployed route adds every delivery it receives
            // (`book-metrics-repo.ts:111`), so that was unbounded invented
            // reading time on the user's daily total. Bank what was really
            // heard, offer it once, and stop.
            phase = .error(msg)
            isPlaying = false
            parkListening()
            postAccruedListening("end")
            stopHeartbeat()
            updateNowPlayingPlayingState(false)

        case .recovering:
            // A presigned URL expired: the actor is refetching the plan and
            // rebuilding the queue, and nothing is audible until it announces
            // playback again. Two things follow, and both are honesty, not
            // polish. The player must not claim to be playing — the lock screen
            // and mini-player would show a running chapter over silence — and
            // the accrual must stop, because a slow refetch on a bad link would
            // otherwise be folded into the next post and added to the listener's
            // daily total (`book-metrics-repo.ts:111`) as time they never spent.
            phase = .recovering
            isPlaying = false
            parkListening()
            updateNowPlayingPlayingState(false)
        }
    }

    // MARK: - Interruption / route change
    //
    // `setupInterruptionObservers()` lives in `AudioPlayerModel+Platform.swift`
    // with the rest of the OS-integration surface (audio session, Now Playing,
    // artwork). Every registration it makes is balanced by the two boundary
    // paths above, which cancel and clear `interruptionTask`, `routeChangeTask`,
    // `mediaResetTask`, and every `lifecycleFlushTasks` entry before this model is
    // released.

    // MARK: - MPNowPlayingInfoCenter / MPRemoteCommandCenter
    //
    // The Now Playing writers and `setupRemoteCommands()` /
    // `detachRemoteCommands()` live in `AudioPlayerModel+Platform.swift` with
    // the rest of the OS-integration surface; they are lock-screen metadata
    // only and neither measure nor post listening time. `remoteCommandTargets`
    // stays here because both boundary paths above must be able to prove every
    // target has been detached.

    /// Deterministic package-test evidence that every retained lifecycle task
    /// and command target has been detached.
    var hasRetainedSessionWorkForTest: Bool {
        sessionHeartbeatTask != nil || playerUpdatesTask != nil ||
            audioSessionSetupTask != nil || interruptionTask != nil ||
            routeChangeTask != nil || mediaResetTask != nil ||
            !lifecycleFlushTasks.isEmpty || prefetchTask != nil ||
            !sessionEventTasks.isEmpty || !remoteCommandTargets.isEmpty
    }
}
