import CoreKit
import Foundation
import Testing
@testable import AIFeature
import Models
import Networking
import Persistence

@Suite("Audio session boundary", .serialized)
struct AudioSessionBoundaryTests {
    @Test("player reset is idempotent and clears account playback state")
    func playerResetIsIdempotent() async throws {
        let plan = AudioNarrationPlan.makeFake(
            bookId: "account-a-book",
            chapterNumber: 3,
            segmentDurations: [10, 20]
        )
        let player = AudioPlayer(repository: FakeAudioRepository(plan: plan))

        try await player.loadChapter(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
        await player.setSleepTimer(.minutes(5))
        await player.play()
        #expect(await player.hasAccountPlaybackStateForTest)

        await player.stopForSessionBoundary()
        await player.stopForSessionBoundary()

        let snapshot = await player.currentState
        #expect(snapshot.plan == nil)
        #expect(snapshot.globalTime == 0)
        #expect(snapshot.timeline.totalDuration == 0)
        #expect(snapshot.segmentIndex == 0)
        #expect(snapshot.isPlaying == false)
        #expect(await player.hasAccountPlaybackStateForTest == false)
        await #expect(throws: CancellationError.self) {
            try await player.loadChapter(bookId: "late-account-a-book", chapterNumber: 1)
        }
    }

    @Test("in-flight plan completion cannot repopulate a stopped player")
    func inFlightPlanCannotRepopulateStoppedPlayer() async {
        let plan = AudioNarrationPlan.makeFake(bookId: "account-a-book", chapterNumber: 4)
        let repository = BlockingAudioRepository(plan: plan)
        let player = AudioPlayer(repository: repository)
        let loadTask = Task {
            try await player.loadChapter(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
        }

        await repository.waitUntilFetchStarts()
        await player.stopForSessionBoundary()
        await repository.releaseFetch()

        await #expect(throws: CancellationError.self) {
            try await loadTask.value
        }
        #expect(await player.currentState.plan == nil)
        #expect(await player.hasAccountPlaybackStateForTest == false)
    }

    @Test("subscriber created after invalidation finishes immediately and is not retained")
    func lateSubscriberFinishesWithoutRetention() async {
        let player = AudioPlayer(repository: FakeAudioRepository())
        await player.stopForSessionBoundary()

        let updates = await player.updates()
        var iterator = updates.makeAsyncIterator()
        let update = await iterator.next()

        #expect(update == nil)
        #expect(await player.hasAccountPlaybackStateForTest == false)
    }

    @Test("model stop cancels retained work and clears all public account state")
    @MainActor
    func modelStopClearsStateAndWork() async {
        let suite = "AudioSessionBoundaryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let plan = AudioNarrationPlan.makeFake(
            bookId: "account-a-book",
            chapterNumber: 2,
            segmentDurations: [10, 20]
        )
        let player = AudioPlayer(repository: FakeAudioRepository(plan: plan))
        let model = AudioPlayerModel(
            player: player,
            preferences: AppPreferences(defaults: defaults, keyPrefix: "account-a.")
        )

        model.handle(.planLoaded(plan, AudioTimeline(durations: [10, 20])))
        model.handle(.timeUpdated(globalTime: 12, segmentIndex: 1))
        model.handle(.playingChanged(true))
        #expect(model.plan?.bookId == "account-a-book")
        #expect(model.hasRetainedSessionWorkForTest)

        await model.stopForSessionBoundary()
        await model.stopForSessionBoundary()
        model.handle(.planLoaded(plan, AudioTimeline(durations: [10, 20])))

        #expect(model.phase == .idle)
        #expect(model.plan == nil)
        #expect(model.currentGlobalTime == 0)
        #expect(model.timeline.totalDuration == 0)
        #expect(model.currentSegmentIndex == 0)
        #expect(model.isPlaying == false)
        #expect(model.sleepTimer == .off)
        // `isDownloaded` was asserted here and the property no longer exists.
        // Its only writer was `downloadChapter`, which this package removed as
        // unreachable production surface (AGENTS §3) — a second writer into the
        // store `DownloadManager` owns — so the flag could only ever read
        // `false`. The retry request that replaced it as cleared-at-teardown
        // state is asserted instead: it names the LEAVING account's chapter, and
        // the next account must not be able to replay it.
        #expect(model.canRetryPlayback == false)
        #expect(model.showMiniPlayer == false)
        #expect(model.hasRetainedSessionWorkForTest == false)
        #expect(await player.hasAccountPlaybackStateForTest == false)
    }

    @Test("reversible boundary invalidates a blocked fetch and detaches controls")
    @MainActor
    func reversibleBoundaryBlocksLatePlayback() async {
        let suite = "AudioSessionBoundaryTests.reversible.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let plan = AudioNarrationPlan.makeFake(bookId: "account-a-book", chapterNumber: 5)
        let repository = BlockingAudioRepository(plan: plan)
        let player = AudioPlayer(repository: repository)
        let model = AudioPlayerModel(
            player: player,
            preferences: AppPreferences(defaults: defaults, keyPrefix: "account-a.")
        )

        let playTask = Task {
            await model.play(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
        }
        await repository.waitUntilFetchStarts()

        let shouldResume = await model.pauseForSessionBoundary()
        #expect(shouldResume == false)
        #expect(model.hasRetainedSessionWorkForTest == false)

        await model.resumeAfterSessionBoundary(shouldResumePlayback: shouldResume)
        await repository.releaseFetch()
        await playTask.value

        #expect(model.plan == nil)
        #expect(model.isPlaying == false)
        #expect(await player.currentState.plan == nil)
        #expect(model.hasRetainedSessionWorkForTest)

        await model.stopForSessionBoundary()
    }

    @Test("final stop wins a blocked reversible resume without recreating work")
    @MainActor
    func finalStopWinsBlockedResume() async {
        let suite = "AudioSessionBoundaryTests.resumeStop.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let player = AudioPlayer(repository: FakeAudioRepository())
        let model = AudioPlayerModel(
            player: player,
            preferences: AppPreferences(defaults: defaults, keyPrefix: "account-a.")
        )
        _ = await model.pauseForSessionBoundary()

        let gate = ResumeActivationGate()
        model.beforeResumeActivationForTest = { await gate.block() }
        let resumeTask = Task {
            await model.resumeAfterSessionBoundary(shouldResumePlayback: true)
        }
        await gate.waitUntilStarted()

        await model.stopForSessionBoundary()
        await gate.release()
        await resumeTask.value
        model.beforeResumeActivationForTest = nil

        #expect(model.hasRetainedSessionWorkForTest == false)
        #expect(model.phase == .idle)
        #expect(model.plan == nil)
        #expect(model.isPlaying == false)
        #expect(await player.hasAccountPlaybackStateForTest == false)
    }

    @Test("reversible pause uses actor-authoritative playback intent")
    @MainActor
    func reversiblePauseUsesAuthoritativePlaybackIntent() async throws {
        let suite = "AudioSessionBoundaryTests.authority.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let player = AudioPlayer(repository: FakeAudioRepository())
        let model = AudioPlayerModel(
            player: player,
            preferences: AppPreferences(defaults: defaults, keyPrefix: "account-a.")
        )

        // A stale optimistic model mirror must not cause an unexpected resume.
        model.handle(.playingChanged(true))
        let staleMirrorResult = await model.pauseForSessionBoundary()
        #expect(staleMirrorResult == false)
        await model.resumeAfterSessionBoundary(shouldResumePlayback: staleMirrorResult)
        #expect(await player.isPlaybackRequestedForTest == false)

        // Conversely, an actor-accepted play wins even before its stream update
        // reaches the model, and a failed sign-out resumes it exactly once.
        //
        // The chapter load is what makes this an ACCEPTED play rather than a
        // requested one: `play()` refuses — and announces nothing — when no
        // chapter is loaded and the queue is empty, because that announcement is
        // what starts billing listening time against silence. The assertions
        // below are unchanged; only the fixture now reaches the state they
        // describe.
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        await player.play()
        let actualPlaybackResult = await model.pauseForSessionBoundary()
        #expect(actualPlaybackResult)
        #expect(await player.isPlaybackRequestedForTest == false)
        await model.resumeAfterSessionBoundary(shouldResumePlayback: actualPlaybackResult)
        #expect(await player.isPlaybackRequestedForTest)
        #expect(model.isPlaying)

        await model.stopForSessionBoundary()
    }
}

private actor ResumeActivationGate {
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var isReleased = false

    func block() async {
        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
        if !isReleased {
            await withCheckedContinuation { continuation in
                releaseWaiter = continuation
            }
        }
    }

    func waitUntilStarted() async {
        if didStart { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        isReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor BlockingAudioRepository: AudioRepository {
    private let plan: AudioNarrationPlan
    private var fetchStarted = false
    private var fetchStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var fetchRelease: CheckedContinuation<Void, Never>?
    private var wasReleased = false

    init(plan: AudioNarrationPlan) {
        self.plan = plan
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        fetchStarted = true
        let waiters = fetchStartWaiters
        fetchStartWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }

        if !wasReleased {
            await withCheckedContinuation { continuation in
                fetchRelease = continuation
            }
        }
        return plan
    }

    func waitUntilFetchStarts() async {
        if fetchStarted { return }
        await withCheckedContinuation { continuation in
            fetchStartWaiters.append(continuation)
        }
    }

    func releaseFetch() {
        wasReleased = true
        fetchRelease?.resume()
        fetchRelease = nil
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {}

    /// Durability is not what this double exercises; it records nothing and
    /// says so, so a caller that trusted a `true` here would keep the time
    /// banked rather than report it recorded.
    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        false
    }

}

// MARK: - Failure visibility

// WP-AUDIO-02 — the failure that used to be silent.
//
// When `loadChapter` failed, `plan` stayed nil, the mini-player gated ITSELF off
// on that nil plan, and a tapped Listen produced NOTHING: no message, no retry,
// no explanation (AGENTS §14). The bar now shows on the phase instead — which
// makes a second obligation: a state the user cannot leave is not a fix, so the
// failure must also be dismissable.

@MainActor
@Suite("Audio failure visibility")
struct AudioFailureVisibilityTests {

    private static let bookId = "b-atomic-habits"

    @Test("a load that fails offline is visible, named and retryable")
    func failedLoadIsVisible() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 1)

        // The bar appears at all — its old gate required a loaded plan, which a
        // failed load never produces.
        #expect(model.showMiniPlayer)
        #expect(model.phase == .offline)
        #expect(model.phase.statusMessage?.isEmpty == false)
        #expect(model.phase.statusSymbolName != nil)
        #expect(model.canRetryPlayback)

        await model.stopForSessionBoundary()
    }

    @Test("a server refusal is reported as itself, not as being offline")
    func serverRefusalIsNotCalledOffline() {
        // Telling a listener to check their connection when the server answered
        // and said no sends them to fix something that is not broken.
        #expect(AudioPlayerPhase.forFailure(AppError.offline) == .offline)
        #expect(AudioPlayerPhase.forFailure(URLError(.notConnectedToInternet)) == .offline)
        #expect(AudioPlayerPhase.isConnectivityFailure(AppError.notFound) == false)
        #expect(
            AudioPlayerPhase.isConnectivityFailure(
                AppError.server(code: "x", message: "y", requestId: nil)
            ) == false
        )
        if case .error = AudioPlayerPhase.forFailure(AppError.notFound) {} else {
            Issue.record("a server refusal must keep its own description")
        }
    }

    @Test("the offline message promises nothing about downloads")
    func offlineMessageMakesNoDownloadClaim() {
        // This app cannot yet play a chapter's audio without a connection
        // (drift ledger: audio-plan.get [offline_playback]). A message telling a
        // listener that downloaded chapters play offline would send them out of
        // range on a promise the device cannot keep.
        let message = AudioPlayerPhase.offline.statusMessage ?? ""
        #expect(message.isEmpty == false)
        #expect(message.lowercased().contains("download") == false)
    }

    @Test("a failed Listen can be dismissed, and does not come back")
    func failureIsDismissable() async throws {
        // The bar is owned by the ROOT tab view, so before this a single failed
        // Listen pinned "Audio unavailable" above every tab for the rest of the
        // session, with no control that could remove it.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        await model.play(bookId: Self.bookId, chapterNumber: 1)
        #expect(model.showMiniPlayer)

        model.dismissPlaybackFailure()

        #expect(model.phase == .idle)
        #expect(model.showMiniPlayer == false)
        // Nothing left on screen to retry from, so nothing claims one is possible.
        #expect(model.canRetryPlayback == false)

        await model.stopForSessionBoundary()
    }

    @Test("dismiss is refused while a chapter is actually playing")
    func dismissCannotHideLivePlayback() async throws {
        // It is a way out of a failure, not a second stop button: hiding a bar
        // over audio that is still playing would be a lie in the other direction.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        model.dismissPlaybackFailure()

        #expect(model.phase == .ready)
        #expect(model.showMiniPlayer)
        #expect(model.plan != nil)

        await model.stopForSessionBoundary()
    }

    @Test("a failed load over a playing chapter keeps its transport, its bar and its minutes")
    func failureOverLivePlaybackCannotHideOrLoseTheAudio() async throws {
        // Nothing pauses or clears the queue before the plan fetch — only a plan
        // that ARRIVES rebuilds it — so a load that fails leaves the PREVIOUS
        // chapter audible while the phase says failure. The failure surface then
        // got three things wrong at once: the play/pause button was replaced by
        // retry+dismiss, so the only in-app transport disappeared; dismiss hid
        // the whole bar (gated on `phase != .idle`) and cleared the lock screen
        // over audio that kept playing; and every millisecond of that audible
        // playback was measured as zero. Reachable in production from
        // `AppRootView`'s `pendingAudioPlay` handler, which fires while another
        // chapter is playing.
        let clock = AudioListeningClock()
        let repository = FlakyPlanRepository(isFailing: false)
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository, bookId: Self.bookId, chapterNumber: 1
        )
        AudioListeningHarness.beginSession(model)
        #expect(model.isPlaying)

        await repository.setFailing(true)
        await model.play(bookId: Self.bookId, chapterNumber: 2)

        #expect(model.phase == .offline)
        // Chapter 1 was never stopped: it is still coming out of the speaker.
        #expect(model.isPlaying)
        // So the bar refuses to be dismissed out from under it, and the X is not
        // offered at all — the view keys on the same property.
        #expect(model.canDismissPlaybackFailure == false)
        model.dismissPlaybackFailure()
        #expect(model.phase == .offline)
        #expect(model.showMiniPlayer)
        #expect(model.plan?.chapterNumber == 1)

        // The audible minutes are measured and reported — against the chapter
        // that is playing, not the one that failed to load.
        #expect(model.hasListeningHeartbeatForTest)
        clock.advance(60)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        #expect(await repository.postedListeningSeconds() == [60.0])
        #expect(await repository.postedChapters() == [1])

        // The transport is still there and still works, and pausing is what
        // makes the bar dismissable.
        await model.togglePlayPause()
        model.handle(.playingChanged(false))
        #expect(model.isPlaying == false)
        #expect(model.canDismissPlaybackFailure)
        model.dismissPlaybackFailure()
        #expect(model.phase == .idle)
        #expect(model.showMiniPlayer == false)

        await model.stopForSessionBoundary()
    }

    @Test("retry replays the same chapter, and succeeds when the link returns")
    func retryReplaysTheSameChapter() async throws {
        let clock = AudioListeningClock()
        let repository = FlakyPlanRepository()
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 4, startAt: 90)
        #expect(model.phase == .offline)

        await repository.setFailing(false)
        await model.retryLastPlay()

        #expect(model.phase.isFailure == false)
        // The SAME chapter, not chapter 1 and not the last one that worked.
        #expect(await repository.requestedChapters.filter { $0 == 4 }.count == 2)

        await model.stopForSessionBoundary()
    }

    @Test("a retry after a finalized boundary does nothing")
    func retryIsRefusedAfterTeardown() async throws {
        let clock = AudioListeningClock()
        let repository = FlakyPlanRepository()
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        await model.play(bookId: Self.bookId, chapterNumber: 4)
        let attempts = await repository.requestedChapters.count

        await model.stopForSessionBoundary()
        await model.retryLastPlay()

        #expect(await repository.requestedChapters.count == attempts)
        #expect(model.phase == .idle)
    }

    @Test("a stopped player shows nothing")
    func stoppedPlayerIsIdle() async throws {
        // The looser mini-player gate must not resurrect a bar for an account
        // that has gone away.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        await model.play(bookId: Self.bookId, chapterNumber: 1)
        #expect(model.showMiniPlayer)

        await model.stopForSessionBoundary()

        #expect(model.phase == .idle)
        #expect(model.showMiniPlayer == false)
        #expect(model.canRetryPlayback == false)
    }
}

/// A link that is down and then comes back, recording exactly what was asked for.
private actor FlakyPlanRepository: AudioRepository {
    private let base = FakeAudioRepository()
    private var isFailing: Bool
    private(set) var requestedChapters: [Int] = []

    /// - Parameter isFailing: whether the link is down to begin with. A test
    ///   that needs a chapter PLAYING before the link drops starts it up.
    init(isFailing: Bool = true) { self.isFailing = isFailing }

    func setFailing(_ failing: Bool) { isFailing = failing }

    /// What actually reached the transport, so a test can assert which chapter a
    /// measured increment was reported against.
    func postedListeningSeconds() async -> [Double?] {
        await base.postedListeningSeconds
    }

    func postedChapters() async -> [Int] {
        let history = await base.sessionEventHistory
        return history.map(\.chapterNumber)
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        requestedChapters.append(chapterNumber)
        if isFailing { throw URLError(.notConnectedToInternet) }
        return .makeFake(bookId: bookId, chapterNumber: chapterNumber)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {
        try await base.postAudioSessionEvent(
            event: event,
            bookId: bookId,
            chapterNumber: chapterNumber,
            sessionId: sessionId,
            increment: increment
        )
    }

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await base.enqueueUnpostedListeningSession(
            bookId: bookId, chapterNumber: chapterNumber,
            sessionId: sessionId, post: post
        )
    }
}
