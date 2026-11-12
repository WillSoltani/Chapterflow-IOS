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
        // Local assets: the load below succeeds, so every segment is inserted
        // into the actor's real `AVQueuePlayer` (see `AudioTransportFixtures` —
        // remote URLs make it do real DNS and HTTP from inside the suite).
        let fixture = try AudioTransportFixtures.silentPlan(
            bookId: "account-a-book",
            chapterNumber: 3,
            segmentDurations: [10, 20]
        )
        defer { fixture.cleanUp() }
        let plan = fixture.plan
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

        // Local assets: the chapter load below succeeds, so its segments are
        // inserted into the actor's real `AVQueuePlayer`.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let player = AudioPlayer(repository: FakeAudioRepository(plan: fixture.plan))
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
        increment: KeyedListeningIncrement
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
