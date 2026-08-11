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
/// - Presigned URL expiry (HTTP 403) is detected from `AVPlayerItem.status == .failed`.
///   The actor saves the current position, re-fetches the plan, and rebuilds the
///   queue seamlessly at the same point.
public actor AudioPlayer {

    // MARK: - Actor state
    //
    // Internal rather than private where the extensions that complete this
    // actor read it: `AudioPlayer+RepositoryWork.swift` owns the repository work
    // (plan fetches, the listening post, expiry recovery). The isolation
    // boundary is unchanged — every member below is still actor state reachable
    // only from the actor's executor.

    private let player = AVQueuePlayer()

    /// Current segment plan.
    var plan: AudioNarrationPlan?

    /// Maps ObjectIdentifier(AVPlayerItem) → segment index for fast lookup.
    private var segmentIndex: [ObjectIdentifier: Int] = [:]

    /// Index of the FIRST segment in the current AVQueuePlayer queue (may differ
    /// from 0 after a seek rebuild or expiry recovery).
    private var queueStartSegmentIndex: Int = 0

    /// Cached timeline built from known segment durations.
    var timeline: AudioTimeline = .init(durations: [])

    /// Latest global time derived from the periodic time observer.
    var currentGlobalTime: Double = 0

    /// Local directory used for offline audio files.
    private var offlineDirectory: URL?

    /// Repository for plan fetches and session events.
    private let repository: any AudioRepository

    /// Book + chapter being played (used for expiry recovery and auto-advance).
    var currentBookId: String = ""
    var currentChapterNumber: Int = 0

    /// Next chapter's plan, prefetched for seamless auto-advance.
    var nextChapterPlan: AudioNarrationPlan?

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

    /// Whether we're in the middle of an expiry-recovery cycle (prevents recursion).
    var isRecovering: Bool = false

    /// Playback intent formed WHILE a recovery is in flight — `nil` when the
    /// listener said nothing during the window.
    ///
    /// A recovery captures the intent it opened with, because its own `pause()`
    /// clears `isPlaybackRequested`. But the actor SUSPENDS across the plan
    /// refetch, and both controls stay live in that window with no phase guard:
    /// the mini-player shows a play glyph while "Reconnecting…" is on screen
    /// (`.recovering` reports not-playing), and the lock-screen play/pause
    /// targets and an interruption ending `.shouldResume` all land here too.
    /// Resuming on the captured value alone would answer the listener's newest
    /// instruction with an older one — a play left with a stopped transport
    /// under a playing UI (a heartbeat billing invented minutes), or a pause
    /// undone tens of seconds later.
    var recoveryIntentOverride: Bool?
    /// Actor-authoritative playback intent. AVPlayer's status can be `.waiting`
    /// while playback is legitimately requested, and the model mirror is async.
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

    // MARK: - Init

    public init(repository: any AudioRepository) {
        self.repository = repository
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
    public func updates() -> AsyncStream<AudioPlaybackUpdate> {
        let id = UUID()
        // Swift 6: [weak self] creates a `var`, which can't be directly captured in
        // @Sendable closures. Copy to a local `let` first; actors are Sendable so the
        // let-bound Optional<AudioPlayer> is safely capturable.
        return AsyncStream { [weak self] continuation in
            let ref: AudioPlayer? = self
            continuation.onTermination = { _ in Task { await ref?.removeContinuation(id: id) } }
            Task { await ref?.addContinuation(continuation, id: id) }
        }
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

    /// Fetches the audio plan from the repository and begins playback preparation.
    ///
    /// - Parameters:
    ///   - bookId: The book identifier.
    ///   - chapterNumber: 1-based chapter number.
    ///   - offlineDirectory: If non-nil, local URLs are preferred over presigned ones.
    ///   - startAt: Global chapter time to seek to before beginning playback.
    public func loadChapter(
        bookId: String,
        chapterNumber: Int,
        offlineDirectory: URL? = nil,
        startAt: Double = 0
    ) async throws {
        guard acceptsSessionWork else { throw CancellationError() }
        let generation = lifecycleGeneration
        currentBookId = bookId
        currentChapterNumber = chapterNumber
        self.offlineDirectory = offlineDirectory
        chapterEndReported = false

        let fetchedPlan = try await repository.fetchPlan(bookId: bookId, chapterNumber: chapterNumber)
        try Task.checkCancellation()
        guard generation == lifecycleGeneration else { throw CancellationError() }
        await applyPlan(fetchedPlan, startAt: startAt)
        guard generation == lifecycleGeneration else { throw CancellationError() }
    }

    /// Applies a (possibly refreshed) plan to the queue, rebuilding from `startAt`.
    private func applyPlan(_ newPlan: AudioNarrationPlan, startAt: Double = 0) async {
        guard acceptsSessionWork else { return }
        plan = newPlan

        // Build timeline from server hints (updated with real durations as assets load).
        let hints = newPlan.segments.map { $0.durationSeconds ?? 60.0 }
        timeline = AudioTimeline(durations: hints)

        await rebuildQueue(from: 0, localOffset: 0)
        guard acceptsSessionWork else { return }

        // Now seek to desired start position.
        if startAt > 0 {
            await seekInternal(to: startAt)
            guard acceptsSessionWork else { return }
        }

        // Bind time observer once (it is stable across rebuilds because the player is stable).
        if timeObserverToken == nil {
            startTimeObserver()
        }

        // Observe failures for expiry recovery.
        startNotificationObservers()

        emit(.planLoaded(newPlan, timeline))
    }

    /// Rebuilds the AVQueuePlayer queue starting from `segmentStartIndex`.
    /// Creates fresh AVPlayerItems from the plan's URLs (or local overrides).
    func rebuildQueue(from segmentStartIndex: Int, localOffset: Double) async {
        guard acceptsSessionWork, let plan else { return }

        player.pause()
        player.removeAllItems()
        segmentIndex = [:]
        queueStartSegmentIndex = segmentStartIndex

        let segments = plan.segments.dropFirst(segmentStartIndex)
        for (offset, segment) in segments.enumerated() {
            let url = resolvedURL(for: segment)
            let item = AVPlayerItem(url: url)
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

    /// Returns the local URL if the segment is cached, otherwise the presigned URL.
    private func resolvedURL(for segment: AudioSegment) -> URL {
        if let dir = offlineDirectory,
           let local = repository.localURL(for: segment.segmentId, in: dir) {
            return local
        }
        return segment.url
    }

    // MARK: - Playback controls

    /// Starts playback — and announces it ONLY when there is something to play.
    ///
    /// The guard is the difference between a measurement and an invention. This
    /// actor's `.playingChanged(true)` is the single edge that starts
    /// `AudioPlayerModel`'s wall-clock accrual and its 30 s reporting loop, and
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
    public func play() {
        guard acceptsSessionWork else { return }
        guard plan != nil, player.currentItem != nil else {
            isPlaybackRequested = false
            return
        }
        isPlaybackRequested = true
        // Recorded only once the guard has passed, so the override is an intent
        // this actor actually acted on. A recovery in flight is about to decide
        // what plays on the far side of its refetch, and it reads this.
        if isRecovering { recoveryIntentOverride = true }
        player.play()
        emit(.playingChanged(true))
    }

    public func pause() {
        guard acceptsSessionWork else { return }
        isPlaybackRequested = false
        // The counterpart of the record in `play()`: a stop asked for during a
        // recovery is the listener's latest word, and without it the resume
        // restored an intent they had already withdrawn — a transport control
        // that did nothing, answered tens of seconds later. Recovery's own
        // internal pauses resolve the override BEFORE they call this, so they
        // cannot overwrite what the listener asked for.
        if isRecovering { recoveryIntentOverride = false }
        player.pause()
        emit(.playingChanged(false))
    }

    /// Stops playback and irreversibly clears all account-owned playback state.
    ///
    /// The operation is idempotent. Incrementing `lifecycleGeneration` before
    /// clearing state ensures a plan fetch, expiry recovery, prefetch, or
    /// download that completes late cannot repopulate the stopped scope.
    public func stopForSessionBoundary() {
        lifecycleGeneration &+= 1
        isInvalidated = true
        isPausedForSessionBoundary = true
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
        }

        plan = nil
        segmentIndex.removeAll(keepingCapacity: false)
        queueStartSegmentIndex = 0
        timeline = .init(durations: [])
        currentGlobalTime = 0
        offlineDirectory = nil
        currentBookId = ""
        currentChapterNumber = 0
        nextChapterPlan = nil
        isRecovering = false
        recoveryIntentOverride = nil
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
        let shouldResumePlayback = isPlaybackRequested
        lifecycleGeneration &+= 1
        isPausedForSessionBoundary = true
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

    public func setRate(_ rate: Float) {
        guard acceptsSessionWork else { return }
        player.rate = rate
        emit(.rateChanged(rate))
    }

    /// Seeks to an exact global chapter time, crossing segment boundaries as needed.
    public func seek(to globalTime: Double) async {
        guard acceptsSessionWork else { return }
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
            // Target is a different segment — rebuild from there.
            let wasPlaying = player.timeControlStatus == .playing
            await rebuildQueue(from: targetSeg, localOffset: localOffset)
            guard acceptsSessionWork else { return }
            if wasPlaying { player.play() }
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

    // `setSleepTimer(_:)` lives in `AudioPlayer+SleepTimer.swift` (this file is
    // at its 600-line budget); `sleepTimerOption` above is the state it records.

    // MARK: - Segment tracking

    private func currentSegmentIndex() -> Int {
        guard let item = player.currentItem else { return queueStartSegmentIndex }
        return segmentIndex[ObjectIdentifier(item)] ?? queueStartSegmentIndex
    }

    // MARK: - Time observer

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
    }

    private func handleTimeUpdate(_ localTime: Double) async {
        guard acceptsSessionWork else { return }
        let segIdx = currentSegmentIndex()
        let globalTime = timeline.globalTime(segmentIndex: segIdx, localOffset: localTime)
        currentGlobalTime = globalTime
        emit(.timeUpdated(globalTime: globalTime, segmentIndex: segIdx))
    }

    // MARK: - Notification observers

    private var notificationTask: Task<Void, Never>?

    private func startNotificationObservers() {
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
