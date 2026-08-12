import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import AIFeature

// WP-CONTRACT-03 round 2, finding 1 — the audio producer must be TRUTHFUL.
//
// Fixing the audio wire activated a path that had been inert (every request
// 400'd for a missing `deltaMs`). Its increments land in
// `POST /book/me/reading-sessions`, whose handler does an unconditional
// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
// onto the same total the product reports as minutes read.
//
// The old producer computed `currentGlobalTime - listeningStartTime` — MEDIA
// position. These tests pin the two confirmed inflations it caused, in the
// units the wire actually carries.

@MainActor
struct ListeningTimeAccountingTests {

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = Date(timeIntervalSince1970: 1_700_000_000)

        var now: Date {
            lock.lock()
            defer { lock.unlock() }
            return instant
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            instant = instant.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private func makeModel(clock: Clock, repository: any AudioRepository = FakeAudioRepository()) -> AudioPlayerModel {
        let suite = "ListeningTimeAccountingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return AudioPlayerModel(
            player: AudioPlayer(repository: repository),
            preferences: AppPreferences(defaults: defaults, keyPrefix: "account-a."),
            listeningClock: { clock.now }
        )
    }

    /// A model whose player has a loaded chapter, so posts reach the repository
    /// instead of being dropped for want of a listening context.
    private func makeLoadedModel(
        clock: Clock,
        repository: FakeAudioRepository
    ) async throws -> AudioPlayerModel {
        let model = makeModel(clock: clock, repository: repository)
        try await model.player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        return model
    }

    /// Starts a measured session the way `play()` does, without transport.
    private func beginSession(_ model: AudioPlayerModel) {
        model.beginListening()
        model.handle(.playingChanged(true))
    }

    // MARK: - Playback rate

    @Test("30 s of wall clock at 2.0x credits 30 s, not the 60 s of media it consumed")
    func playbackRateDoesNotInflateListeningTime() async {
        let clock = Clock()
        let model = makeModel(clock: clock)
        beginSession(model)
        model.handle(.timeUpdated(globalTime: 0, segmentIndex: 0))
        model.handle(.rateChanged(2.0))

        clock.advance(30)
        // Media advanced 60 s at 2.0x. The old producer posted that number.
        model.handle(.timeUpdated(globalTime: 60, segmentIndex: 0))
        model.handle(.playingChanged(false))

        #expect(model.listeningAccrual.unconfirmedMs == 30_000)
        #expect(model.rate == 2.0)

        await model.stopForSessionBoundary()
    }

    // MARK: - Seeks and skips

    @Test("a 60 s forward skip adds no listening time")
    func forwardSkipAddsNothing() async {
        let clock = Clock()
        let model = makeModel(clock: clock)
        beginSession(model)
        model.handle(.timeUpdated(globalTime: 0, segmentIndex: 0))

        clock.advance(10)
        await model.skipForward()
        // The playhead jumped a minute ahead; no wall clock passed with it.
        model.handle(.timeUpdated(globalTime: 70, segmentIndex: 0))
        model.handle(.playingChanged(false))

        // Old producer: 70_000 ms, of which 60_000 were never listened to.
        #expect(model.listeningAccrual.unconfirmedMs == 10_000)

        await model.stopForSessionBoundary()
    }

    @Test("an explicit seek re-anchors instead of banking the jump")
    func seekReAnchors() async {
        let clock = Clock()
        let model = makeModel(clock: clock)
        beginSession(model)
        model.handle(.timeUpdated(globalTime: 0, segmentIndex: 0))

        clock.advance(5)
        await model.seek(to: 600)
        model.handle(.timeUpdated(globalTime: 600, segmentIndex: 0))
        clock.advance(5)
        model.handle(.playingChanged(false))

        #expect(model.listeningAccrual.unconfirmedMs == 10_000)

        await model.stopForSessionBoundary()
    }

    // MARK: - Paused time

    @Test("pause/resume credits only the wall clock spent actually playing")
    func pausedTimeIsNotCredited() async {
        let clock = Clock()
        let model = makeModel(clock: clock)
        beginSession(model)

        clock.advance(20)
        model.handle(.playingChanged(false))   // 20 s listened
        clock.advance(300)                     // five minutes paused
        model.handle(.playingChanged(true))
        clock.advance(15)                      // 15 s more
        model.handle(.playingChanged(false))

        #expect(model.listeningAccrual.unconfirmedMs == 35_000)

        await model.stopForSessionBoundary()
    }

    @Test("no time accrues while parked, however long the gap")
    func parkedTimeNeverResumesOnItsOwn() async {
        let clock = Clock()
        let model = makeModel(clock: clock)
        beginSession(model)

        clock.advance(10)
        model.handle(.playingChanged(false))
        clock.advance(3_600)
        // A seek or rate change arriving while paused must not restart the clock.
        model.handle(.rateChanged(1.5))
        await model.skipBackward()
        clock.advance(3_600)

        #expect(model.listeningAccrual.unconfirmedMs == 10_000)

        await model.stopForSessionBoundary()
    }

    // MARK: - What reaches the wire

    @Test("the posted increment is the measured wall clock, once")
    func postOffersTheMeasuredIncrementExactlyOnce() async {
        let clock = Clock()
        let model = makeModel(clock: clock)
        beginSession(model)
        model.handle(.rateChanged(2.0))

        clock.advance(45)
        model.handle(.timeUpdated(globalTime: 90, segmentIndex: 0))
        model.postAccruedListening("heartbeat")

        let post = model.listeningAccrual.inFlight
        #expect(post?.deltaMs == 45_000)
        // This is exactly the value handed to the wire.
        #expect(Double(post?.deltaMs ?? 0) / 1000 == 45.0)
        // Single-flight: a second offer while the first is transmitting yields
        // nothing, because the deployed route adds every delivery it receives.
        #expect(model.listeningAccrual.beginPost(at: clock.now) == nil)

        await model.stopForSessionBoundary()
    }

    // The two tests above read the accrual's OWN bookkeeping. That is not
    // enough on its own: everything between the accrual and
    // `postAudioSessionEvent(listeningSeconds:)` — the millisecond→second
    // conversion in `postAccruedListening`, the `AudioPlayer` hop — is
    // invisible to them, so a rate multiplication reintroduced at the hand-off
    // would leave `unconfirmedMs` truthful and still inflate the wire. These
    // two assert on the argument the repository actually received.

    @Test("the transport receives the measured wall clock, not rate-scaled media")
    func transportReceivesWallClockNotMediaPosition() async throws {
        // Local assets: `makeLoadedModel` loads the chapter through the actor,
        // which queues every segment into a real `AVQueuePlayer` (see
        // `AudioTransportFixtures` — remote URLs make it do real DNS and HTTP).
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = Clock()
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = try await makeLoadedModel(clock: clock, repository: repository)
        beginSession(model)
        model.handle(.rateChanged(2.0))
        model.handle(.timeUpdated(globalTime: 0, segmentIndex: 0))

        clock.advance(30)
        // Media advanced 60 s at 2.0x; 30 s of listening happened.
        model.handle(.timeUpdated(globalTime: 60, segmentIndex: 0))
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        let posted = await repository.postedListeningSeconds
        #expect(posted == [30.0])
        let history = await repository.sessionEventHistory
        #expect(history.map(\.event) == ["heartbeat"])
        #expect(history.first?.bookId == "b-atomic-habits")
        // Accepted, so the accrual released it — exactly once.
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }

    @Test("a skip and an already-accepted interval both reach the transport as nothing")
    func transportGetsNoPhantomOrRepeatedIncrement() async throws {
        // Local assets: `makeLoadedModel` loads the chapter through the actor,
        // which queues every segment into a real `AVQueuePlayer` (see
        // `AudioTransportFixtures` — remote URLs make it do real DNS and HTTP).
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = Clock()
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = try await makeLoadedModel(clock: clock, repository: repository)
        beginSession(model)
        model.handle(.timeUpdated(globalTime: 0, segmentIndex: 0))

        clock.advance(10)
        await model.skipForward()
        model.handle(.timeUpdated(globalTime: 70, segmentIndex: 0))
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        // 10 s of wall clock; the 60 s the playhead jumped are not listening.
        #expect(await repository.postedListeningSeconds == [10.0])

        // The route is an unconditional ADD, so a tick with nothing new to
        // report must transmit nothing rather than re-deliver the accepted
        // interval.
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        #expect(await repository.postedListeningSeconds == [10.0])
        #expect(await repository.sessionEventCount == 1)

        await model.stopForSessionBoundary()
    }

    @Test("a measured increment survives the deployed validator")
    func measuredIncrementIsRepresentableOnTheWire() throws {
        let endpoint = try Endpoints.postAudioSessionEvent(
            event: "heartbeat",
            bookId: "b-1",
            chapterNumber: 3,
            sessionId: "s-1",
            listeningSeconds: 45_000.0 / 1000
        )
        let body = try #require(endpoint.httpBody)
        let json = try #require(
            try JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        #expect(json["deltaMs"] as? Int == 45_000)
    }

    // MARK: - Which reading DAY an increment lands on

    @Test("a live post carries the instant the interval ended")
    func livePostCarriesOccurredAt() async throws {
        // The deployed route buckets by `occurredAt`
        // (`app/app/api/book/me/reading-sessions/route.ts:56-60`) and defaults
        // to server NOW when the key is absent. The live producer used to send
        // a bare duration, so the reading day was whatever day the request
        // happened to arrive on — and an increment can arrive late: a refused
        // one is banked and answered for up to 24 h later.
        // Local assets: `makeLoadedModel` loads the chapter through the actor,
        // which queues every segment into a real `AVQueuePlayer` (see
        // `AudioTransportFixtures` — remote URLs make it do real DNS and HTTP).
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = Clock()
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = try await makeLoadedModel(clock: clock, repository: repository)
        beginSession(model)

        clock.advance(30)
        let ended = clock.now
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        #expect(await repository.postedListeningSeconds == [30.0])
        #expect(await repository.postedOccurredAt == [ended])

        await model.stopForSessionBoundary()
    }

    // MARK: - Chapter changes

    @Test("listening the server has not accepted survives picking another chapter")
    func unconfirmedListeningSurvivesAChapterChange() async throws {
        // `play()` runs on every chapter change. It used to replace the accrual
        // wholesale, so measured-but-unaccepted listening — a chapter finished
        // offline, or simply before the 30 s heartbeat came round — was deleted
        // by the most ordinary thing a listener does next. The bank is not
        // chapter-scoped: the deployed route credits it to the reading DAY
        // (`…/reading-sessions/route.ts:56-60`).
        // Local assets: `makeLoadedModel` loads the chapter through the actor,
        // which queues every segment into a real `AVQueuePlayer` (see
        // `AudioTransportFixtures` — remote URLs make it do real DNS and HTTP).
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = Clock()
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = try await makeLoadedModel(clock: clock, repository: repository)
        beginSession(model)

        clock.advance(30)
        model.handle(.playingChanged(false))
        #expect(model.listeningAccrual.unconfirmedMs == 30_000)
        // Nothing has been offered yet, so nothing can have been accepted.
        #expect(await repository.sessionEventCount == 0)

        await model.play(bookId: "b-atomic-habits", chapterNumber: 2)
        // The 30 s are still owed to the user, not discarded with the chapter.
        #expect(model.listeningAccrual.unconfirmedMs == 30_000)

        // The gap between the two sittings is never credited — only clock that
        // passes from the new chapter's first instant.
        clock.advance(10)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        #expect(await repository.postedListeningSeconds == [40.0])
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }

    @Test("switching chapters mid-play credits the tail, never the silent load")
    func chapterSwitchWhilePlayingDoesNotBankTheLoadSilence() async throws {
        // The scenario the carry exists for: the listener picks the next chapter
        // WHILE the current one is playing, so the accrual is still measuring
        // when `play()` runs.
        //
        // Nothing else parks it. `AudioPlayer.loadChapter` fetches the plan and
        // `rebuildQueue` pauses the queue player (`AudioPlayer.swift:210`)
        // without emitting `.playingChanged(false)`. `play()` then calls
        // `setRate`, whose `.rateChanged` folds [last observation → now] in one
        // go — and that span contains the whole plan fetch, during which the
        // player was SILENT. The deployed route adds every millisecond it is
        // handed (`book-metrics-repo.ts:111`), so the load latency would be
        // posted as listening the app never measured.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = Clock()
        let repository = FakeAudioRepository(plan: fixture.plan)
        // Only the first chapter-2 fetch is slow, so neither the concurrent
        // prefetch of chapter 3 nor an expiry-recovery refetch can move the
        // clock: the arithmetic below is exact and free of wall-clock sleeps.
        let slowLoad = SlowLoadingRepository(base: repository, costedChapter: 2) {
            clock.advance(20)
        }
        let model = makeModel(clock: clock, repository: slowLoad)
        try await model.player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        beginSession(model)

        // 30 s of real chapter-1 listening, still measuring — no pause, no park.
        clock.advance(30)
        #expect(model.listeningAccrual.isMeasuring)

        // 20 s of silence burned inside the load. Well under the 90 s
        // `maxCountedGapSeconds` ceiling, so nothing else would swallow it.
        await model.play(bookId: "b-atomic-habits", chapterNumber: 2)
        #expect(await repository.fetchCallCount >= 1)

        // 10 s of real chapter-2 listening.
        clock.advance(10)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        // 40 s were listened to; 20 s of load silence were not. The pre-fix
        // producer posted 60.
        #expect(await repository.postedListeningSeconds == [40.0])
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }

    // MARK: - Account boundary

    @Test("a finalized session boundary discards unposted listening time")
    func sessionBoundaryDropsUnpostedTime() async {
        let clock = Clock()
        let model = makeModel(clock: clock)
        beginSession(model)
        clock.advance(30)

        await model.stopForSessionBoundary()

        // The account is gone; its unposted minutes must not be credited to
        // whoever signs in next.
        #expect(model.listeningAccrual.unconfirmedMs == 0)
    }

    // MARK: - Cancellation

    @Test("a listening post cancelled in flight is retired, never re-sent as a second charge")
    func cancelledListeningPostIsNotResent() async throws {
        // RED if `postListeningSession` treats cancellation as rejection. Every
        // session boundary cancels the in-flight session tasks
        // (`pauseForSessionBoundary()`), and a DISMISSED sign-out resumes on the
        // same accrual — so re-banking a cancelled post re-offers, on the very
        // next tick, an increment the server may already have applied. The route
        // is an unconditional `ADD totalActiveMs :delta` with no
        // `Idempotency-Key` (`book-metrics-repo.ts:111`), so that second
        // delivery is a real double-charge on the daily total the listener sees.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = Clock()
        let repository = CancelledInFlightRepository(plan: fixture.plan)
        let model = makeModel(clock: clock, repository: repository)
        try await model.player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        beginSession(model)
        model.handle(.timeUpdated(globalTime: 0, segmentIndex: 0))

        clock.advance(30)
        model.postAccruedListening("heartbeat")
        // The request reached the handler and the server applied the ADD; the
        // response has not come back yet.
        await repository.waitUntilCommitted()
        #expect(await repository.committedSeconds == [30.0])

        // A sign-out prompt appears and is then dismissed.
        let shouldResume = await model.pauseForSessionBoundary()
        // Retired, because a cancellation on this route is indistinguishable
        // from acceptance. Holding it here is what bills 30 s twice.
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.resumeAfterSessionBoundary(shouldResumePlayback: shouldResume)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        // The next tick has nothing to offer: no verbatim re-send.
        #expect(await repository.committedSeconds == [30.0])

        await model.stopForSessionBoundary()
    }
}

/// A repository that COMMITS the increment and is then cancelled before it can
/// answer — the one outcome a client cannot tell apart from a rejection.
///
/// The deployed route applies `ADD totalActiveMs :delta` the moment the handler
/// runs, so `committedSeconds` is what the reader's daily total actually gained.
/// A second entry here is a double-charge, whatever the client believes.
private actor CancelledInFlightRepository: AudioRepository {
    private let base: FakeAudioRepository
    private(set) var committedSeconds: [Double] = []

    /// The plan is passed in so the assets it names are REAL local files: the
    /// actor queues them into a live `AVQueuePlayer` (see `AudioTransportFixtures`).
    init(plan: AudioNarrationPlan) {
        base = FakeAudioRepository(plan: plan)
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        try await base.fetchPlan(bookId: bookId, chapterNumber: chapterNumber)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? {
        base.localURL(for: segmentId, in: directory)
    }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {
        committedSeconds.append(Double(increment.deltaMs) / 1000)
        // The server has now applied the increment. The client is cancelled
        // before the response lands: `APIClient` normalises that into
        // `CancellationError`, which is what `Task.sleep` throws here.
        for _ in 0..<2_000 {
            try await Task.sleep(for: .milliseconds(2))
        }
        throw CancellationError()
    }

    func waitUntilCommitted() async {
        while committedSeconds.isEmpty {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Forwards to the fake so a test can assert what became durable when a
    /// post was cancelled in flight.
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

/// A repository whose plan fetch COSTS wall clock on the injected test clock.
///
/// A chapter load is silent for as long as the network takes, and that silence
/// is the seam the producer must not bank. `FakeAudioRepository` returns
/// instantly, so the seam is invisible to it; this wrapper makes the load take
/// measurable time on the same clock the accrual reads, without a real sleep.
/// Everything else is forwarded to the wrapped fake, which stays the single
/// recorder of what reached the wire.
private actor SlowLoadingRepository: AudioRepository {
    private let base: FakeAudioRepository
    private let costedChapter: Int
    /// Advances the test clock. Invoked at most once, before the first fetch of
    /// ``costedChapter`` is served.
    private let chargeLoadLatency: @Sendable () -> Void
    private var hasCharged = false

    init(
        base: FakeAudioRepository,
        costedChapter: Int,
        chargeLoadLatency: @escaping @Sendable () -> Void
    ) {
        self.base = base
        self.costedChapter = costedChapter
        self.chargeLoadLatency = chargeLoadLatency
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        // Charged ONCE, and only for the chapter under test. The concurrent
        // prefetch of the following chapter, and any expiry-recovery refetch the
        // unreachable fake asset URLs provoke, must not move the clock — the
        // arithmetic under assertion has to be a function of the test's own
        // `advance` calls, never of when a background task happened to run.
        if chapterNumber == costedChapter, !hasCharged {
            hasCharged = true
            chargeLoadLatency()
        }
        return try await base.fetchPlan(bookId: bookId, chapterNumber: chapterNumber)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? {
        base.localURL(for: segmentId, in: directory)
    }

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
