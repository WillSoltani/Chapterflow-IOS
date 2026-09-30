@preconcurrency import AVFoundation
import Foundation
import Models

// MARK: - AudioPlayer

/// Swift `actor` that drives an `AVQueuePlayer` for gapless multi-segment audio narration.
///
/// ## Design
/// - All `AVQueuePlayer` interactions happen from within the actor's executor.
/// - The player emits ``AudioPlaybackUpdate`` values via an `AsyncStream`; the
///   consuming ``AudioPlayerModel`` iterates them on `@MainActor`.
/// - A single global timeline (``AudioTimeline``) maps global chapter time onto
///   per-segment local offsets so seeking and 15-second skips cross segment
///   boundaries transparently.
/// - A failed item is recovered by re-fetching the plan only when the plan has
///   expired (`expiresAt`) or the failure is not a connectivity one; a lost
///   connection lands in an offline phase with no plan GET (CL-084). Every plan
///   GET this actor makes on its own is capped (CL-083,
///   `AudioPlayer+BillableFetch.swift`).
public actor AudioPlayer {

    // MARK: - Actor state
    //
    // Internal rather than private where the extensions that complete this
    // actor read it: `AudioPlayer+RepositoryWork.swift` owns the repository work
    // (plan fetches, the listening post, expiry recovery) and
    // `AudioPlayer+Transport.swift` owns the transport and the listener's
    // intent. The isolation boundary is unchanged — every member below is still
    // actor state reachable only from the actor's executor.

    let player = AVQueuePlayer()

    /// Current segment plan.
    var plan: AudioNarrationPlan?

    /// Maps ObjectIdentifier(AVPlayerItem) → segment index for fast lookup.
    var segmentIndex: [ObjectIdentifier: Int] = [:]

    /// Index of the FIRST segment in the current AVQueuePlayer queue (may differ
    /// from 0 after a seek rebuild or expiry recovery).
    var queueStartSegmentIndex: Int = 0

    /// Cached timeline built from known segment durations.
    var timeline: AudioTimeline = .init(durations: [])

    /// Latest global time derived from the periodic time observer.
    var currentGlobalTime: Double = 0

    /// Local directory used for offline audio files.
    var offlineDirectory: URL?

    /// The media-type hints for the segments of a chapter loaded FROM A
    /// DOWNLOAD, keyed by segment id (WP-AUDIO-OFFLINE-01).
    ///
    /// Empty for a streamed chapter. The download store's files carry no
    /// extension, and `AVURLAsset` rejects such a URL outright, so a queue built
    /// without these plays nothing at all — see ``DownloadedAudioChapter``.
    var offlineMediaTypes: [String: String] = [:]

    /// Repository for plan fetches and session events.
    private let repository: any AudioRepository

    /// The download owner's read-only answer to "is this chapter on the device?"
    ///
    /// `nil` in previews and compile-only compositions, which is not the same as
    /// "not downloaded": with no owner to ask, nothing here has measured
    /// anything, and every answer below is `.absent(.undetermined)`.
    private let downloadedPlans: (any DownloadedAudioPlanProviding)?

    /// Book + chapter being played (used for expiry recovery and auto-advance).
    var currentBookId: String = ""
    var currentChapterNumber: Int = 0

    /// Next chapter's plan, prefetched for seamless auto-advance.
    var nextChapterPlan: AudioNarrationPlan?

    /// The chapter whose next-chapter prefetch has been started, so the time
    /// observer starts it once per chapter rather than on every tick (CL-083).
    var nextChapterPrefetchStartedFor: AudioPlanFetchCap.Key?

    /// The 60 s per-chapter cap on every plan GET this actor makes on its own —
    /// prefetch, expiry recovery, the prefetch chained after an auto-advance.
    /// `?mode=plan` is billable (CL-083).
    var planFetchCap = AudioPlanFetchCap()

    /// The clock the cap and the plan-expiry rule read. Injected for tests.
    let now: @Sendable () -> Date

    /// The media-type hints belonging to ``nextChapterPlan``, empty when that
    /// plan is a streamed one. Kept beside it so the chapter boundary queues a
    /// downloaded next chapter with the hints its files need, rather than with
    /// the ones the chapter just finished happened to leave behind.
    var nextChapterMediaTypes: [String: String] = [:]

    /// Sleep-timer cancellation handle.
    var sleepTimerTask: Task<Void, Never>?

    /// The sleep timer the listener actually chose.
    ///
    /// Kept because ``SleepTimerOption/endOfChapter`` has no timer to cancel: it
    /// is a rule the chapter boundary has to consult. Without it
    /// `handleChapterEnd` auto-advanced regardless, so "End of chapter" was a
    /// control that changed nothing — and once the boundary announced its
    /// playback, the lock screen reported a chapter the listener had stopped.
    var sleepTimerOption: SleepTimerOption = .off
    /// Test seam: queues built from fresh items (a media-services reset must rebuild).
    var queueRebuildsForTest = 0

    /// The recovery cycle that currently holds the re-entrancy guard, if any.
    ///
    /// A plain `Bool` was STRANDABLE, and not through one door: the flag was
    /// cleared at the end of ``handleItemFailure(error:)`` under a generation
    /// check, so any exit that skipped that line left it set — a session
    /// boundary (which bumps the generation), and equally a recovery whose task
    /// is cancelled while its refetch SUCCEEDS, which returns at the guard with
    /// the generation unchanged. Left set, the `!isRecovering` guard at the top
    /// of that function discards every later failure for the life of this actor:
    /// no `pause()`, no `.error`, no recovery, over a queue that keeps rolling
    /// into the segments behind the failed one.
    ///
    /// The token is what makes the release both UNCONDITIONAL and safe. Each
    /// recovery takes its own, releases it from a `defer` (so every exit clears
    /// it, rather than a list of remembered doors), and releases only its OWN:
    /// a recovery abandoned at a boundary cannot clear the guard of the one that
    /// started after it.
    var activeRecoveryToken: UInt64?
    private var recoveryTokenSeed: UInt64 = 0

    /// Where the listener asked to be, said INSIDE a recovery window.
    ///
    /// The recovery restores the position it saved before its refetch. A seek or
    /// a 15 s skip made while "Reconnecting…" is up moved the playhead after that
    /// snapshot was taken, so restoring the snapshot silently undid it: the
    /// listener skipped back over the sentence they missed, watched the time
    /// label move, and the chapter resumed tens of seconds later exactly where it
    /// had been. HONOURED rather than refused, for the same reason a play or a
    /// pause given in the window is honoured — the window is invisible to the
    /// person using the app, and the last instruction is the one that counts.
    /// Refusing would need a way to say so, and there is nowhere to say it.
    ///
    /// Deliberately not `currentGlobalTime` read on the far side: the periodic
    /// time observer also writes that, and a queue emptied by `removeAllItems()`
    /// reports whatever `AVQueuePlayer` has left. This records only what the
    /// LISTENER asked for, and is cleared with the guard it belongs to.
    var seekRequestedDuringRecovery: Double?

    /// Whether an expiry-recovery cycle is in flight (prevents recursion).
    var isRecovering: Bool { activeRecoveryToken != nil }

    /// Takes the recovery guard, returning the token that releases it.
    func beginRecovery() -> UInt64 {
        recoveryTokenSeed &+= 1
        activeRecoveryToken = recoveryTokenSeed
        seekRequestedDuringRecovery = nil
        return recoveryTokenSeed
    }

    /// Releases the recovery guard, but only if `token` still holds it.
    func endRecovery(_ token: UInt64) {
        if activeRecoveryToken == token {
            activeRecoveryToken = nil
            seekRequestedDuringRecovery = nil
        }
    }

    /// What the LISTENER wants: the one thing a recovery may not destroy.
    ///
    /// Formed and withdrawn ONLY by ``play()`` and ``pause()`` — the listener's
    /// transport controls, the lock-screen targets, an interruption that ends
    /// with `.shouldResume`, and the chapter boundary this actor advances on its
    /// own. A stop this actor makes for its own reasons (``suspendTransport()``,
    /// used by a queue rebuild and by the recovery) leaves it standing, and the
    /// path that made that stop owes a ``reconcileTransportToIntent()`` when its
    /// window closes.
    ///
    /// Keeping it apart from `isPlaybackRequested` is the fix for a recovery
    /// that could neither hear nor keep an instruction: the actor SUSPENDS
    /// across the plan refetch, and both transports stay live in that window
    /// with no phase guard (the mini-player shows a PLAY glyph while
    /// "Reconnecting…" is up, because `.recovering` reports not-playing). An
    /// intent snapshot taken before the recovery's own stop answered the
    /// listener's newest instruction with an older one, in both directions: a
    /// play left with a stopped transport under a playing UI — a heartbeat
    /// billing invented minutes to a route that adds every millisecond it is
    /// handed — or a pause undone tens of seconds later.
    var playbackIntent = false

    /// Whether this actor is asking `AVQueuePlayer` to run RIGHT NOW.
    ///
    /// The transport half of the pair above, and deliberately not inferred from
    /// `AVPlayer`: its status can be `.waitingToPlayAtSpecifiedRate` while
    /// playback is legitimately requested, and the model mirror is async. Every
    /// stop clears it, including the ones the listener never asked for.
    var isPlaybackRequested = false

    /// Whether all segments in the plan have finished.
    var chapterEndReported: Bool = false

    /// Invalidates late async completions when the owning account scope ends.
    var lifecycleGeneration: UInt64 = 0
    private var isInvalidated = false
    private var isPausedForSessionBoundary = false

    var acceptsSessionWork: Bool {
        !isInvalidated && !isPausedForSessionBoundary
    }

    var remoteRepository: any AudioRepository { repository }

    /// The durable-write seam, reachable WITHOUT entering the actor.
    ///
    /// A listening hand-off runs while its owner is being torn down, and hopping
    /// onto this actor to fetch the repository would put a suspension point
    /// between claiming the intervals and recording them — on a path where the
    /// actor is also being invalidated. `repository` is an immutable `Sendable`
    /// existential, so reading it needs no isolation.
    public nonisolated var listeningOutbox: any AudioRepository { repository }
    var remoteGeneration: UInt64 { lifecycleGeneration }
    /// What a measured increment is reported against: the chapter actually
    /// LOADED, not the one most recently asked for. `loadChapter` sets
    /// `currentBookId`/`currentChapterNumber` BEFORE it fetches, so after a
    /// fetch that fails those name a chapter this player never held while the
    /// previous one is still queued and audible — and its listening would reach
    /// the route's per-book usage write (`…/reading-sessions/route.ts:96-115`)
    /// tagged with a book the listener did not hear. `plan` is replaced only by
    /// `applyPlan`, i.e. once a chapter is really in the queue.
    var remoteListeningContext: (bookId: String, chapterNumber: Int)? {
        if let plan { return (plan.bookId, plan.chapterNumber) }
        return currentBookId.isEmpty ? nil : (currentBookId, currentChapterNumber)
    }
    func acceptsRemoteWork(_ generation: UInt64? = nil) -> Bool {
        acceptsSessionWork && (generation.map { $0 == lifecycleGeneration } ?? true)
    }

    // MARK: - AsyncStream output

    private var continuations: [UUID: AsyncStream<AudioPlaybackUpdate>.Continuation] = [:]

    // The time observer token is `Any` (non-Sendable); isolated access inside actor is safe.
    private nonisolated(unsafe) var timeObserverToken: Any?

    /// +1 per `addPeriodicTimeObserver`, -1 per `removeTimeObserver`.
    ///
    /// The count exists because the token alone cannot be asserted on: it is
    /// `Any`, so a test can see THAT one is held but not how many were taken.
    /// Two live tokens mean two timers firing into one player, and a token
    /// still registered when the player deallocates traps AVFoundation outright
    /// (SIGTRAP, the PR #105 regression). The invariant is therefore a number:
    /// never above 1 while the player lives, and 0 by the time it is torn down.
    private var timeObserverBalance = 0

    // MARK: - Init

    public init(
        repository: any AudioRepository,
        downloadedPlans: (any DownloadedAudioPlanProviding)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.repository = repository
        self.downloadedPlans = downloadedPlans
        self.now = now
    }

    // MARK: - Deinit

    deinit {
        // Remove the periodic time observer BEFORE AVQueuePlayer is released.
        // AVFoundation traps (signal 5 / SIGTRAP) on macOS 26 when an AVPlayer
        // is deallocated while a live observer token is still registered — the
        // timer can fire into the partially-freed player. removeTimeObserver(_:)
        // must be balanced with every addPeriodicTimeObserver call.
        // timeObserverToken is nonisolated(unsafe) so it is reachable from deinit.
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
        // Cancel background tasks so their for-await loops exit and stop posting
        // notifications or timer callbacks after the actor has been freed.
        sleepTimerTask?.cancel()
        notificationTask?.cancel()
    }

    // MARK: - AsyncStream

    /// Returns a stream of playback updates. The caller consumes this on `@MainActor`.
    /// Multiple subscribers are supported.
    ///
    /// The continuation is registered SYNCHRONOUSLY, before this returns. It
    /// used to be handed to a detached `Task`, which left a window in which the
    /// caller held a stream this actor had not connected yet — and anything
    /// emitted in that window was delivered to nobody, silently and for good.
    /// This function is already actor-isolated (every caller `await`s it), so
    /// there is nothing to hop to: registering here closes the window outright.
    public func updates() -> AsyncStream<AudioPlaybackUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<AudioPlaybackUpdate>.makeStream()
        // Swift 6: [weak self] creates a `var`, which can't be directly captured in
        // @Sendable closures. Copy to a local `let` first; actors are Sendable so the
        // let-bound Optional<AudioPlayer> is safely capturable.
        continuation.onTermination = { [weak self] _ in
            let ref: AudioPlayer? = self
            Task { await ref?.removeContinuation(id: id) }
        }
        addContinuation(continuation, id: id)
        return stream
    }

    private func addContinuation(_ c: AsyncStream<AudioPlaybackUpdate>.Continuation, id: UUID) {
        guard !isInvalidated else {
            c.finish()
            return
        }
        continuations[id] = c
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    func emit(_ update: AudioPlaybackUpdate) {
        for c in continuations.values { c.yield(update) }
    }

    // MARK: - Load plan
    //
    // `loadChapter(bookId:chapterNumber:offlineDirectory:startAt:)` and
    // `applyPlan` live in `AudioPlayer+RepositoryWork.swift` (this file is at
    // its 600-line budget), which owns the one rule this actor gained in
    // WP-AUDIO-OFFLINE-01: a chapter whose audio is already on the device is
    // played FROM the device, and the network is never asked.

    /// The download owner's read-only answer, or `.absent(.undetermined)` when
    /// there is no owner to ask.
    ///
    /// Never `.absent(.notDownloaded)` by default: with nothing asked, nothing
    /// has been measured, and a "not downloaded" answer would send the listener
    /// to download a book that may already be on the device.
    func downloadedAudio(bookId: String, chapterNumber: Int) async -> DownloadedAudioAvailability {
        guard let downloadedPlans else { return .absent(.undetermined) }
        return await downloadedPlans.downloadedAudio(bookId: bookId, chapterNumber: chapterNumber)
    }

    // `rebuildQueue(from:localOffset:)`, `play()`, `pause()` and the rest of the
    // transport live in `AudioPlayer+Transport.swift` (this file is at its
    // 600-line budget). That file also owns the intent/transport distinction
    // `playbackIntent` and `isPlaybackRequested` above record.

    /// Stops playback and irreversibly clears all account-owned playback state.
    ///
    /// The operation is idempotent. Incrementing `lifecycleGeneration` before
    /// clearing state ensures a plan fetch, expiry recovery, prefetch, or
    /// download that completes late cannot repopulate the stopped scope.
    public func stopForSessionBoundary() {
        lifecycleGeneration &+= 1
        isInvalidated = true
        isPausedForSessionBoundary = true
        playbackIntent = false
        isPlaybackRequested = false

        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerOption = .off
        notificationTask?.cancel()
        notificationTask = nil

        player.pause()
        player.removeAllItems()
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
            timeObserverBalance -= 1
        }

        plan = nil
        segmentIndex.removeAll(keepingCapacity: false)
        queueStartSegmentIndex = 0
        timeline = .init(durations: [])
        currentGlobalTime = 0
        offlineDirectory = nil
        offlineMediaTypes.removeAll(keepingCapacity: false)
        currentBookId = ""
        currentChapterNumber = 0
        nextChapterPlan = nil
        nextChapterMediaTypes.removeAll(keepingCapacity: false)
        activeRecoveryToken = nil
        seekRequestedDuringRecovery = nil
        chapterEndReported = false

        emit(.playingChanged(false))
        for continuation in continuations.values {
            continuation.finish()
        }
        continuations.removeAll(keepingCapacity: false)
    }

    /// Reversibly quiesces this scope. Any fetch or recovery that began before
    /// the boundary is generation-invalidated, while already loaded playback
    /// state is retained so a failed sign-out can resume the same account.
    public func pauseForSessionBoundary() async -> Bool {
        guard !isInvalidated, !isPausedForSessionBoundary else { return false }
        // The listener's intent, not the transport request: a boundary that
        // lands while a recovery holds the transport stopped must still resume
        // the audio the listener never stopped asking for.
        let shouldResumePlayback = playbackIntent
        lifecycleGeneration &+= 1
        isPausedForSessionBoundary = true
        playbackIntent = false
        isPlaybackRequested = false

        let sleepTask = sleepTimerTask
        sleepTimerTask = nil
        sleepTask?.cancel()
        let observerTask = notificationTask
        notificationTask = nil
        observerTask?.cancel()

        player.pause()
        emit(.playingChanged(false))

        await sleepTask?.value
        await observerTask?.value
        return shouldResumePlayback
    }

    /// Reactivates a reversibly quiesced scope. Playback itself is resumed by
    /// `AudioPlayerModel` only when it was playing before the boundary.
    public func resumeAfterSessionBoundary() {
        guard !isInvalidated, isPausedForSessionBoundary else { return }
        lifecycleGeneration &+= 1
        isPausedForSessionBoundary = false
        discardRecoveryStrandedByBoundary()
        if plan != nil {
            startNotificationObservers()
        }
    }

    // `setSleepTimer(_:)` lives in `AudioPlayer+SleepTimer.swift` and
    // `setRate(_:)`, `seek(to:)`, the 15 s skips and `currentSegmentIndex()` in
    // `AudioPlayer+Transport.swift` (this file is at its 600-line budget);
    // `sleepTimerOption` above is the state the sleep timer records.

    // MARK: - Time observer

    /// Binds the periodic time observer once. The player is stable across queue
    /// rebuilds, so the token must be taken exactly once and released exactly
    /// once (`deinit` traps otherwise — see the note there).
    func bindTimeObserverIfNeeded() {
        guard timeObserverToken == nil else { return }
        startTimeObserver()
    }

    private func startTimeObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 1000)
        // Capture via nonisolated trampoline to avoid Swift 6 var-capture warning.
        timeObserverToken = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self] time in
            let seconds = time.seconds
            Task { await self?.handleTimeUpdate(seconds) }
        }
        timeObserverBalance += 1
    }

    private func handleTimeUpdate(_ localTime: Double) async {
        guard acceptsSessionWork else { return }
        let segIdx = currentSegmentIndex()
        let globalTime = timeline.globalTime(segmentIndex: segIdx, localOffset: localTime)
        currentGlobalTime = globalTime
        emit(.timeUpdated(globalTime: globalTime, segmentIndex: segIdx))
        startNextChapterPrefetchIfEarned()
    }

    // MARK: - Notification observers

    private var notificationTask: Task<Void, Never>?

    func startNotificationObservers() {
        notificationTask?.cancel()
        notificationTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                // Item finished playing
                group.addTask {
                    for await notification in NotificationCenter.default.notifications(
                        named: AVPlayerItem.didPlayToEndTimeNotification
                    ) {
                        guard let item = notification.object as? AVPlayerItem else { continue }
                        await self?.handleItemDidFinish(item)
                    }
                }
                // Item failed
                group.addTask {
                    for await notification in NotificationCenter.default.notifications(
                        named: AVPlayerItem.failedToPlayToEndTimeNotification
                    ) {
                        guard let item = notification.object as? AVPlayerItem else { continue }
                        await self?.handleItemFailure(item)
                    }
                }
            }
        }
    }

    private func handleItemDidFinish(_ item: AVPlayerItem) async {
        guard acceptsSessionWork else { return }
        // Check if this was the last segment.
        guard let plan else { return }
        let idx = segmentIndex[ObjectIdentifier(item)] ?? 0
        if idx >= plan.segments.count - 1 {
            await handleChapterEnd()
        } else {
            let nextIdx = idx + 1
            emit(.segmentChanged(nextIdx))
        }
    }

    // MARK: - Snapshot for UI

    public var currentState: AudioPlayerSnapshot {
        AudioPlayerSnapshot(
            globalTime: currentGlobalTime,
            timeline: timeline,
            segmentIndex: currentSegmentIndex(),
            isPlaying: player.timeControlStatus == .playing,
            rate: player.rate,
            plan: plan
        )
    }

    // MARK: - Rate for expiry test support

    /// Saves the current global time — used by tests to verify recovery position.
    public var savedGlobalTimeForTest: Double { currentGlobalTime }

    /// Deterministic teardown evidence for package tests.
    var hasAccountPlaybackStateForTest: Bool {
        plan != nil || !currentBookId.isEmpty || currentChapterNumber != 0 ||
            currentGlobalTime != 0 || sleepTimerTask != nil || notificationTask != nil ||
            timeObserverToken != nil || !continuations.isEmpty
    }

    var isPlaybackRequestedForTest: Bool { isPlaybackRequested }

    /// Live periodic-time-observer registrations — the PR #105 balance.
    var timeObserverBalanceForTest: Int { timeObserverBalance }

    /// The listener's intent, separately from the transport request above.
    ///
    /// Test seam, and the two are only worth asserting apart: the claim a
    /// recovery has to keep is that its own stop clears the REQUEST while
    /// leaving the INTENT standing, and no other observable distinguishes them
    /// while the window is open.
    var playbackIntentForTest: Bool { playbackIntent }

    /// Whether an expiry recovery still holds the re-entrancy guard.
    ///
    /// Test seam for the strandings this actor has had twice: the guard is
    /// observable from outside only through failures it silently discards, which
    /// is exactly what made both doors easy to miss.
    var isRecoveringForTest: Bool { isRecovering }

    /// Drives the auto-advance path that a finished last segment triggers.
    ///
    /// Test seam. `handleItemDidFinish` is reachable only from an
    /// `AVPlayerItem.didPlayToEndTimeNotification` carrying an item this actor
    /// built, so the emitted sequence of a chapter boundary — the one place the
    /// actor starts playback on its own — is otherwise unobservable.
    func handleChapterEndForTest() async {
        await handleChapterEnd()
    }

    /// Waits until a stream returned by ``updates()`` is actually subscribed.
    ///
    /// Test seam, and it is about a real hazard rather than tidiness:
    /// `updates()` registers its continuation from a detached `Task`, so a test
    /// that emits immediately after subscribing can observe NOTHING and still
    /// pass — a green assertion about an emission that never arrived.
    ///
    /// - Returns: `false` when the bound was reached with no subscriber. The
    ///   caller MUST assert on it: a gate that merely returns after N yields
    ///   lets the suite proceed on a false premise, and one that waits forever
    ///   hangs a parallel run instead of failing it.
    @discardableResult
    func awaitSubscriberForTest(maxYields: Int = 10_000) async -> Bool {
        var yields = 0
        while continuations.isEmpty, yields < maxYields {
            yields += 1
            await Task.yield()
        }
        return !continuations.isEmpty
    }
}
